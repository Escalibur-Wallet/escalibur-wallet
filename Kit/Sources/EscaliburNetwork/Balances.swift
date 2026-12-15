import EscaliburChains
import EscaliburCore
import Foundation

/// Quanto de um ativo uma conta tem, nas unidades da rede.
public struct Holding: Sendable, Codable, Hashable {
    public let asset: Asset
    public let amount: BigUInt

    public init(asset: Asset, amount: BigUInt) {
        self.asset = asset
        self.amount = amount
    }
}

/// Um token que esta na conta e nao esta na lista conferida nem nas moedas custom.
///
/// Aparece em "Outros tokens", com o selo de nao verificado, fora do total enquanto nao
/// houver preco por contrato numa fonte confiavel. Com algum motivo de suspeita
/// (`TokenSafety`), fica atras de "Mostrar suspeitos".
public struct UnlistedHolding: Sendable, Codable, Hashable {
    /// `origin == .discovered`; nome e simbolo ja limpos para a tela.
    public let asset: Asset
    public let amount: BigUInt
    public let reasons: [TokenSafety.Reason]
    /// A logo do contrato pela lista de tokens do CoinGecko, quando foi ela que achou o
    /// token (`TokenListScan`). Opcional para o cache gravado antes.
    public let logo: URL?
    /// As casas decimais nao foram lidas no contrato (a chamada `decimals()` falhou): as que a
    /// tela usa sao as do indexador, ou zero. Com casas de uma fonte de fora, a quantidade pode
    /// estar errada em muitas ordens de grandeza, e o token fica sem valor em moeda (pentest
    /// final, C1). Opcional para o cache gravado antes.
    public let decimalsUnread: Bool?
    /// Na EVM: a prova do canario (`BalanceService.canary`) nao fechou. O contrato nao respondeu ao canario, ou nao
    /// confirmou o saldo do dono no mesmo lote, e nao da para afirmar que o saldo e desta conta e nao de qualquer
    /// endereco. Aparece na carteira como antes, mas nao conta como movimento na busca de uso (`UsageCheck`). `nil`: provado,
    /// ou de uma rede sem a prova, ou do cache gravado antes deste campo.
    public let balanceUnproven: Bool?

    public init(asset: Asset, amount: BigUInt, reasons: [TokenSafety.Reason], logo: URL? = nil, decimalsUnread: Bool? = nil,
                balanceUnproven: Bool? = nil) {
        self.asset = asset
        self.amount = amount
        self.reasons = reasons
        self.logo = logo
        self.decimalsUnread = decimalsUnread
        self.balanceUnproven = balanceUnproven
    }

    public var isSuspicious: Bool { !reasons.isEmpty }

    /// Pode ter preco na tela: sem suspeita e com as casas lidas na rede.
    public var canBePriced: Bool { !isSuspicious && decimalsUnread != true }

    /// Os motivos sao calculados no texto cru (caractere invisivel so aparece nele); a
    /// tela recebe o texto limpo.
    static func make(
        chain: Chain, kind: Asset.Kind, symbol rawSymbol: String, name rawName: String, decimals: Int, amount: BigUInt,
        flagged: Bool = false, logo: URL? = nil, decimalsUnread: Bool = false, balanceUnproven: Bool = false
    ) -> UnlistedHolding {
        let reasons = TokenSafety.reasons(
            symbol: rawSymbol, name: rawName, chainID: chain.id, kind: kind, amount: amount, decimals: decimals,
            unsolicited: TokenSafety.arrivesUnsolicited(chain), flaggedBySource: flagged
        )
        let symbol = TokenSafety.clean(rawSymbol, limit: TokenSafety.symbolLimit)
        let name = TokenSafety.clean(rawName, limit: TokenSafety.nameLimit)
        let shownSymbol = symbol.isEmpty ? CustomToken.fallbackSymbol(kind) : symbol
        let asset = Asset(
            chainID: chain.id, kind: kind, symbol: shownSymbol, name: name.isEmpty ? shownSymbol : name,
            decimals: decimals, coingeckoID: nil, isStablecoin: false, origin: .discovered
        )
        // Suspeito nunca ganha logo: a logo e parte da isca.
        return UnlistedHolding(asset: asset, amount: amount, reasons: reasons, logo: reasons.isEmpty ? logo : nil,
                               decimalsUnread: decimalsUnread ? true : nil, balanceUnproven: balanceUnproven ? true : nil)
    }

    /// Primeiro os que nao levantam suspeita, depois pelo simbolo.
    static func sorted(_ items: [UnlistedHolding]) -> [UnlistedHolding] {
        items.sorted { ($0.isSuspicious ? 1 : 0, $0.asset.symbol.lowercased(), $0.asset.id) < ($1.isSuspicious ? 1 : 0, $1.asset.symbol.lowercased(), $1.asset.id) }
    }
}

/// O saldo de uma conta numa rede.
public struct ChainBalance: Sendable, Codable, Hashable {
    public let chainID: String
    public let holdings: [Holding]
    /// XRP Ledger, Stellar, Tron e TON: a conta so passa a existir no primeiro
    /// recebimento minimo. `false` muda o que a tela de receber diz.
    public let accountExists: Bool
    /// Tokens que chegaram e nao estao na lista curada nem nas moedas custom.
    public let unknownTokenCount: Int
    public let fetchedAt: Date
    /// Os mesmos tokens, um por um, quando a rede diz quais sao. Opcional para o cache
    /// gravado antes deste campo continuar abrindo; `nil` tambem quando a fonte que
    /// respondeu so da a moeda nativa.
    public let unlisted: [UnlistedHolding]?
    /// XRP Ledger e Stellar: quanto da moeda nativa a rede prende enquanto a conta existir
    /// (a reserva da conta e de cada objeto dela). Esta no saldo, mas nao pode sair: nao e
    /// "disponivel". `nil` onde a rede nao prende nada (e no cache antigo).
    public let reservedNative: BigUInt?
    /// Ativos (`Asset.id`) cuja leitura falhou nesta rodada: nao estao em `holdings`, mas nao
    /// se sabe se zeraram. O aviso de recebimento nao os conta como enviados (senao a volta
    /// deles avisava o saldo inteiro como recebido). `nil` no cache antigo e onde tudo foi lido.
    public let unread: [String]?
    /// So no aviso de recebimento das redes UTXO: o valor confirmado de cada endereco, para
    /// guardar e comparar endereco por endereco na proxima rodada.
    public let perAddress: [String: UInt64]?
    /// Pentest de 15/12/2026, D12: o ultimo saldo conhecido dos ativos em `unread` (o token da lista cujo `balanceOf` falhou
    /// agora), so para a tela, apagado e com o aviso da rede. NUNCA esta em `holdings`: enviar, o Max, a troca e a ponte leem
    /// `holdings` e tratam o token como sem saldo lido. Antes ele sumia da carteira ate a proxima leitura boa. `nil` onde
    /// tudo foi lido (e no cache antigo).
    public let carried: [Holding]?
    /// Pentest de 15/12/2026, L1: a hora da ultima leitura DE VERDADE de cada ativo em `carried` (o id do ativo). Levado de
    /// rodada em rodada, o saldo guarda a hora em que foi lido, e nao a da rodada que o levou. `nil` no cache antigo (vale
    /// `fetchedAt` da rodada de antes, a melhor que ha).
    public let carriedReadAt: [String: Date]?

    /// L1: passado isto sem uma leitura de verdade, o saldo levado sai do total da carteira e a linha diz desde quando nao e
    /// lido ("Não lido desde …"), apagada.
    public static let carriedCountsFor: TimeInterval = 6 * 3_600

    public init(
        chainID: String, holdings: [Holding], accountExists: Bool, unknownTokenCount: Int, fetchedAt: Date,
        unlisted: [UnlistedHolding]? = nil, reservedNative: BigUInt? = nil, unread: [String]? = nil, perAddress: [String: UInt64]? = nil,
        carried: [Holding]? = nil, carriedReadAt: [String: Date]? = nil
    ) {
        self.chainID = chainID
        self.reservedNative = reservedNative
        self.unread = unread
        self.perAddress = perAddress
        self.carried = carried?.isEmpty == false ? carried : nil
        self.carriedReadAt = self.carried == nil || carriedReadAt?.isEmpty != false ? nil : carriedReadAt
        self.holdings = holdings
        self.accountExists = accountExists
        self.unknownTokenCount = unlisted?.count ?? unknownTokenCount
        self.fetchedAt = fetchedAt
        self.unlisted = unlisted
    }

    /// A leitura nova com o ultimo saldo conhecido dos ativos que ela nao leu (pentest de 15/12/2026, D12): para cada id em
    /// `unread`, o saldo da leitura anterior desta rede (lido nela, ou ja levado dela), em `carried`. O que a leitura nova leu
    /// nunca e trocado, e `holdings` fica como veio. Sem leitura anterior, ou com o ativo zerado nela, nada e levado.
    public func carryingUnread(from previous: ChainBalance?) -> ChainBalance {
        let missing = Set(unread ?? [])
        guard !missing.isEmpty, let previous, previous.chainID == chainID else { return self }
        let read = Set(holdings.map(\.asset.id))
        var seen = Set<String>()
        let kept = (previous.holdings + (previous.carried ?? [])).filter { held in
            missing.contains(held.asset.id) && !read.contains(held.asset.id) && !held.amount.isZero && seen.insert(held.asset.id).inserted
        }
        guard !kept.isEmpty else { return self }
        // L1: lido na rodada anterior, a hora dela; ja levado nela, a hora que ele trazia (ou, no cache antigo, a da rodada).
        let readIDs = Set(previous.holdings.map(\.asset.id))
        var readAt: [String: Date] = [:]
        for held in kept {
            readAt[held.asset.id] = readIDs.contains(held.asset.id)
                ? previous.fetchedAt : (previous.carriedReadAt?[held.asset.id] ?? previous.fetchedAt)
        }
        return ChainBalance(chainID: chainID, holdings: holdings, accountExists: accountExists, unknownTokenCount: unknownTokenCount,
                            fetchedAt: fetchedAt, unlisted: unlisted, reservedNative: reservedNative, unread: unread,
                            perAddress: perAddress, carried: kept, carriedReadAt: readAt)
    }

    /// L1: a hora da ultima leitura de verdade do ativo levado (nil: o ativo nao esta em `carried`).
    public func carriedReadTime(_ assetID: String) -> Date? {
        guard carried?.contains(where: { $0.asset.id == assetID }) == true else { return nil }
        return carriedReadAt?[assetID] ?? fetchedAt
    }

    /// L1: os ativos levados sem leitura de verdade ha mais de `carriedCountsFor` (ou com a hora no futuro, o relogio que
    /// voltou): fora do total, com "Não lido desde …" na linha.
    public func carriedOutsideTotal(now: Date) -> Set<String> {
        Set((carried ?? []).compactMap { held in
            guard let at = carriedReadTime(held.asset.id) else { return nil }
            return at > now || now.timeIntervalSince(at) > Self.carriedCountsFor ? held.asset.id : nil
        })
    }

    /// O que da para mover de um ativo: o saldo menos a reserva, na moeda nativa.
    public func available(_ holding: Holding) -> BigUInt {
        guard holding.asset.kind == .native, let reservedNative else { return holding.amount }
        return holding.amount.subtractingReportingUnderflow(reservedNative) ?? BigUInt()
    }
}

/// Leitura de saldo, so leitura, por rede.
///
/// Consulta endereco por endereco, nunca por xpub: mandar a xpub a um provedor
/// entregaria a carteira inteira (docs/seguranca.md §5.5).
///
/// Mostra tudo o que a conta tem: os tokens da lista conferida, as moedas custom do dono
/// e, onde a rede ou um indexador sem chave diz quais sao, os outros (`unlisted`), cada um
/// com os motivos de suspeita calculados aqui. Nas redes EVM o indexador so diz quais
/// contratos a conta tem: o saldo e as casas decimais exibidos sao relidos na propria
/// rede (`balanceOf` e `decimals` pelo Multicall3), nunca confiados ao indexador.
public actor BalanceService {
    public static let shared = BalanceService()

    private let client: HTTPClient
    /// Todas as leituras passam por aqui (os testes trocam por respostas gravadas).
    private let transport: ReaderTransport
    private let evmProviders: [String: [ProviderPool.Provider]]
    private let xrplProviders: [ProviderPool.Provider]
    /// Indexador de tokens EVM sem chave, por rede (`Endpoints.evmTokenIndex`).
    private let tokenIndex: [String: ProviderPool.Provider]
    private let solanaProviders: [ProviderPool.Provider]
    private let tronProviders: [ProviderPool.Provider]
    private let tonProviders: [ProviderPool.Provider]
    private let stellarProviders: [ProviderPool.Provider]
    private var pools: [String: ProviderPool] = [:]
    /// Nome, simbolo e casas de TRC-20 fora da lista, lidos uma vez por sessao: tres
    /// chamadas por token, e a TronGrid sem chave corta acima de ~2 por segundo.
    private var tronMetadata: [String: (name: String, symbol: String, decimals: Int)] = [:]
    /// Redes EVM sem indexador (e a BNB Chain, quando a Alchemy nao responde): a lista de
    /// tokens do CoinGecko (`TokenListScan`), por rede, e a ultima varredura, por rede e
    /// dono. Desligado nos testes gravados.
    private let listScanEnabled: Bool
    private var tokenLists: [String: (tokens: [IndexedToken], fetchedAt: Date)] = [:]
    private var listScans: [String: (held: [IndexedToken], scannedAt: Date)] = [:]

    public init(client: HTTPClient = .shared) {
        self.init(
            client: client, transport: client, evm: Endpoints.evm, xrpl: Endpoints.xrpl, tokenIndex: Endpoints.evmTokenIndex,
            solana: Endpoints.solana, tron: Endpoints.tron, ton: Endpoints.ton, stellar: Endpoints.stellar, listScan: true
        )
    }

    init(
        client: HTTPClient, transport: ReaderTransport, evm: [String: [ProviderPool.Provider]], xrpl: [ProviderPool.Provider],
        tokenIndex: [String: ProviderPool.Provider] = [:], solana: [ProviderPool.Provider] = Endpoints.solana,
        tron: [ProviderPool.Provider] = Endpoints.tron, ton: [ProviderPool.Provider] = Endpoints.ton,
        stellar: [ProviderPool.Provider] = Endpoints.stellar, listScan: Bool = false
    ) {
        self.listScanEnabled = listScan
        self.client = client
        self.transport = transport
        self.evmProviders = evm
        self.xrplProviders = xrpl
        self.tokenIndex = tokenIndex
        self.solanaProviders = solana
        self.tronProviders = tron
        self.tonProviders = ton
        self.stellarProviders = stellar
    }

    private func pool(_ key: String, _ providers: [ProviderPool.Provider]) -> ProviderPool {
        if let existing = pools[key] { return existing }
        let created = ProviderPool(providers, draws: transport.drawsProviders)
        pools[key] = created
        return created
    }

    /// Saldo de uma rede. `addresses` tem um endereco, salvo nas redes UTXO, onde
    /// entram os enderecos de recebimento e troco ja usados. `custom`: as moedas custom
    /// do dono (as de outras redes sao ignoradas aqui).
    public func balance(chain: Chain, addresses: [String], custom: [Asset] = []) async throws -> ChainBalance {
        let mine = custom.filter { $0.chainID == chain.id && $0.isCustom && TokenRegistry.listed(chainID: chain.id, kind: $0.kind) == nil }
        switch chain.family {
        case .evm: return try await evm(chain, address: addresses[0], custom: mine)
        case .utxo: return try await utxo(chain, addresses: addresses)
        case .solana: return try await solana(addresses[0], custom: mine)
        case .xrpl: return try await xrpl(addresses[0], custom: mine)
        case .stellar: return try await stellar(addresses[0], custom: mine)
        case .tron: return try await tron(addresses[0], custom: mine)
        case .ton: return try await ton(addresses[0], custom: mine)
        case .sui: return try await SuiReader.shared.displayBalance(owner: addresses[0])
        case .cardano: return try await CardanoReader.shared.displayBalance(owner: addresses[0])
        case .polkadot: return try await PolkadotReader.shared.displayBalance(owner: addresses[0])
        case .near: return try await NEARReader.shared.displayBalance(owner: addresses[0])
        case .aptos: return try await AptosReader.shared.displayBalance(owner: addresses[0])
        }
    }

    // MARK: Transporte

    private func getJSON(_ url: URL, timeout: TimeInterval = 10) async throws -> StrictJSON {
        try StrictJSON.parse(try await transport.send(.get(url, timeout: timeout)))
    }

    private func postJSON(_ url: URL, _ body: StrictJSON) async throws -> StrictJSON {
        try StrictJSON.parse(try await transport.send(.post(url, body)))
    }

    // MARK: EVM

    /// A moeda nativa (`eth_getBalance`) e um `eth_call` ao Multicall3 com o `balanceOf`
    /// de todos os tokens: os da lista, as moedas custom e os que o indexador diz que a
    /// conta tem (um lote a cada `Multicall3.maxCallsPerBatch`). Para os descobertos com
    /// saldo, mais um lote com o `decimals()` e a prova do canario (`canary`): o token que
    /// da saldo a um endereco que ninguem usa sai da lista. Um token por `eth_call` multiplicaria as
    /// chamadas pelo tamanho da lista e esgotaria a cota dos RPCs gratuitos. So exibicao,
    /// com um provedor; o saldo de um envio vem do leitor de estado, em dois.
    private func evm(_ chain: Chain, address: String, custom: [Asset]) async throws -> ChainBalance {
        let pool = pool(chain.id, evmProviders[chain.id] ?? [])
        let transport = self.transport
        let native: BigUInt = try await pool.first { provider in
            try await EVMReader.call(transport, provider.baseURL, "eth_getBalance", [.string(address), .string("latest")]).quantity("eth_getBalance")
        }
        var holdings = [Holding(asset: .native(chain), amount: native)]
        guard let owner = try? EVMAddress(address) else {
            return ChainBalance(chainID: chain.id, holdings: holdings, accountExists: true, unknownTokenCount: 0, fetchedAt: .now)
        }
        var known = Set<String>()
        var entries: [(asset: Asset, contract: EVMAddress)] = []
        for asset in TokenRegistry.assets(on: chain) + custom {
            guard case .token(let contract) = asset.kind, let address = try? EVMAddress(contract),
                  known.insert(address.checksummed.lowercased()).inserted
            else { continue }
            entries.append((asset, address))
        }
        let indexed = await discoverEVM(chain, owner: owner, excluding: known, pool: pool)
        let amounts = await Self.tokenBalances(
            chain: chain, owner: owner, tokens: entries.map(\.contract) + indexed.map(\.contract), pool: pool, transport: transport
        )
        var unread: [String] = []
        for (entry, amount) in zip(entries, amounts.prefix(entries.count)) {
            if let amount, !amount.isZero { holdings.append(Holding(asset: entry.asset, amount: amount)) }
            if amount == nil { unread.append(entry.asset.id) }
        }
        guard tokenIndex[chain.id] != nil || (listScanEnabled && TokenListScan.url(chain) != nil) else {
            return ChainBalance(chainID: chain.id, holdings: holdings, accountExists: true, unknownTokenCount: 0, fetchedAt: .now,
                                unread: unread.isEmpty ? nil : unread)
        }
        let held: [(token: IndexedToken, amount: BigUInt)] = zip(indexed, amounts.dropFirst(entries.count)).compactMap { token, amount in
            guard let amount, !amount.isZero else { return nil }
            return (token, amount)
        }
        // Por token com saldo, tres chamadas no mesmo lote (`proofBatch` nunca separa as tres): o saldo do canario, o do
        // dono de novo e as casas decimais (`proofCalls`).
        let proof = await Self.uint256Calls(
            chain: chain, calls: held.flatMap { entry in Self.proofCalls(owner: owner, token: entry.token.contract) },
            pool: pool, transport: transport, batch: Self.proofBatch
        )
        let unlisted = held.enumerated().compactMap { index, entry -> UnlistedHolding? in
            let verdict = Self.canaryVerdict(owner: proof[3 * index + 1], canary: proof[3 * index])
            // Saldo para quem nunca existiu: nao e saldo de ninguem. Fora da carteira e da busca de uso.
            if verdict == .faker { return nil }
            // As casas lidas na rede valem; as do indexador so na falta delas, e ai sem valor em moeda.
            let read = proof[3 * index + 2].flatMap(\.uint64).flatMap { $0 <= 36 ? Int($0) : nil }
            return .make(
                chain: chain, kind: .token(contract: entry.token.contract.checksummed), symbol: entry.token.symbol, name: entry.token.name,
                decimals: read ?? entry.token.decimals ?? 0, amount: entry.amount, flagged: entry.token.flagged, logo: entry.token.logo,
                decimalsUnread: read == nil, balanceUnproven: verdict == .unproven
            )
        }
        return ChainBalance(
            chainID: chain.id, holdings: holdings, accountExists: true, unknownTokenCount: 0, fetchedAt: .now,
            unlisted: UnlistedHolding.sorted(unlisted), unread: unread.isEmpty ? nil : unread
        )
    }

    /// Os contratos ERC-20 que o indexador diz que a conta tem, menos os ja conhecidos.
    /// Sem indexador (X Layer, Sonic), os da lista de tokens do CoinGecko com saldo
    /// (`TokenListScan`); na BNB Chain a lista e a reserva da Alchemy, quando ela falha.
    /// Indexador ou lista fora do ar nao derruba o saldo: a lista conferida e as moedas
    /// custom continuam.
    private func discoverEVM(_ chain: Chain, owner: EVMAddress, excluding known: Set<String>, pool: ProviderPool) async -> [IndexedToken] {
        guard let provider = tokenIndex[chain.id] else {
            return await scanTokenList(chain, owner: owner, excluding: known, pool: pool)
        }
        let found: [IndexedToken]
        do {
            found = try await TokenIndex.fetch(provider, owner: owner, transport: transport)
        } catch {
            // So as redes com lista do CoinGecko (`TokenListScan.platforms`) tem reserva.
            return await scanTokenList(chain, owner: owner, excluding: known, pool: pool)
        }
        var seen = known
        return Array(found.filter { seen.insert($0.contract.checksummed.lowercased()).inserted }.prefix(TokenIndex.maxTokens))
    }

    // MARK: A prova do canario

    /// Um endereco que ninguem usa, por dono e por token: os 20 ultimos bytes de keccak256("escalibur.canario" ‖ dono ‖
    /// contrato). Ha tokens de golpe cujo `balanceOf` devolve saldo para qualquer endereco (na BNB Chain, POSI
    /// `0x5CA42204…6706` e TANGYUAN `0x683e9dCf…2024`, 10/12/2026): na varredura da lista de tokens eles apareciam em toda
    /// carteira, e a busca de uso (`UsageCheck`) abria a passphrase com uma letra trocada como "ja teve movimento".
    ///
    /// Por que o contrato nao escapa (pensado como atacante):
    /// - Ele so recebe o endereco consultado. Para tratar o canario como especial teria de reconhece-lo, e para isso
    ///   precisaria do dono que o gerou: o dono nao vem na chamada (e consultado depois, no mesmo lote), e inverter o
    ///   keccak nao da. O "zero para o canario e saldo para o resto" nao tem como saber qual e o canario.
    /// - "Saldo so para endereco com cara de EOA nova" (sem codigo, sem saldo): o canario e uma EOA nova. Na conferencia
    ///   que importa, a passphrase errada, o dono tambem e: o contrato responde igual aos dois. Dono com saldo nativo ou
    ///   nonce ja e movimento pelo rastro (`EVMReader.accountFootprint`), sem depender de token.
    /// - Resposta por `tx.origin`, `msg.sender`, bloco ou estado: o canario e o dono de novo vao no mesmo `aggregate3`,
    ///   o mesmo bloco, a mesma origem e o mesmo remetente (o Multicall3). O `aggregate3` usa `call`, entao o contrato pode
    ///   contar as chamadas dentro da transacao; por isso o canario vem antes do dono: a primeira chamada ao token no lote
    ///   da prova e o canario, e na leitura de saldo (outro `eth_call`) a primeira e o dono. Quem da saldo a "primeira" da
    ///   ao canario e cai; quem nega a primeira nao chega a ter saldo.
    /// - O que fica de fora: um contrato que de saldo a uma fracao `p` dos enderecos por um criterio nos bits (o canario e
    ///   um endereco qualquer, entao cai nessa fracao com a mesma chance): escapa com chance p·(1-p), no maximo 1/4. Esse
    ///   token so aparece numa parte das carteiras, nao em todas. Na rede sem Multicall3, cada chamada e um `eth_call` e o
    ///   mesmo bloco nao e garantido.
    static func canary(owner: EVMAddress, token: EVMAddress) -> EVMAddress {
        let digest = Hash.keccak256(Array("escalibur.canario".utf8) + owner.bytes + token.bytes)
        return EVMAddress(bytes: Array(digest.suffix(20))) ?? .zero
    }

    /// As tres chamadas da prova de um token, nesta ordem: o canario, o dono de novo e as casas decimais.
    static func proofCalls(owner: EVMAddress, token: EVMAddress) -> [Multicall3.Call] {
        [Multicall3.Call(target: token, data: ERC20.balanceOf(owner: canary(owner: owner, token: token))),
         Multicall3.Call(target: token, data: ERC20.balanceOf(owner: owner)),
         Multicall3.Call(target: token, data: ERC20.decimals())]
    }

    /// O lote da prova: multiplo de 3, para as tres chamadas de um token irem sempre no mesmo `aggregate3`.
    static let proofBatch = Multicall3.maxCallsPerBatch / 3 * 3

    enum CanaryVerdict: Equatable { case proven, faker, unproven }

    /// O canario com saldo e golpe; zerado, com o dono confirmado no mesmo lote, prova. O resto (canario sem resposta,
    /// dono sem resposta ou zerado agora) nao prova nem derruba: o token continua na carteira, mas nao conta como uso.
    static func canaryVerdict(owner: BigUInt?, canary: BigUInt?) -> CanaryVerdict {
        guard let canary else { return .unproven }
        guard canary.isZero else { return .faker }
        guard let owner, !owner.isZero else { return .unproven }
        return .proven
    }

    /// A varredura inteira no maximo a cada `TokenListScan.scanLifetime`; no intervalo,
    /// os que tinham saldo (o saldo deles e relido junto com os outros tokens).
    private func scanTokenList(_ chain: Chain, owner: EVMAddress, excluding known: Set<String>, pool: ProviderPool) async -> [IndexedToken] {
        guard listScanEnabled, let url = TokenListScan.url(chain) else { return [] }
        let key = "\(chain.id):\(owner.checksummed.lowercased())"
        let now = Date()
        let unknown: ([IndexedToken]) -> [IndexedToken] = { tokens in tokens.filter { !known.contains($0.contract.checksummed.lowercased()) } }
        if let scan = listScans[key], now.timeIntervalSince(scan.scannedAt) < TokenListScan.scanLifetime, now >= scan.scannedAt {
            return unknown(scan.held)
        }
        if tokenLists[chain.id].map({ now.timeIntervalSince($0.fetchedAt) >= TokenListScan.listLifetime }) ?? true,
           let data = try? await transport.send(.get(url, timeout: 20)), let parsed = try? TokenListScan.parse(data, chain: chain) {
            tokenLists[chain.id] = (parsed, now)
        }
        guard let tokens = tokenLists[chain.id]?.tokens else { return unknown(listScans[key]?.held ?? []) }
        let candidates = unknown(tokens)
        let balances = await Self.uint256Calls(
            chain: chain, calls: candidates.map { Multicall3.Call(target: $0.contract, data: ERC20.balanceOf(owner: owner)) },
            pool: pool, transport: transport, batch: TokenListScan.scanBatch
        )
        // Varredura sem nenhuma resposta nao apaga a anterior.
        guard balances.contains(where: { $0 != nil }) else { return unknown(listScans[key]?.held ?? []) }
        let held = zip(candidates, balances).compactMap { token, amount -> IndexedToken? in
            guard let amount, !amount.isZero else { return nil }
            return token
        }
        listScans[key] = (Array(held.prefix(TokenIndex.maxTokens)), now)
        return listScans[key]?.held ?? []
    }

    /// O saldo de cada token, na ordem pedida; `nil` onde a leitura falhou. Lote que
    /// falha em todos os provedores deixa os seus tokens de fora, como o token que nao
    /// respondia deixava antes: a moeda nativa e os outros lotes continuam na tela.
    static func tokenBalances(
        chain: Chain, owner: EVMAddress, tokens: [EVMAddress], pool: ProviderPool, transport: ReaderTransport
    ) async -> [BigUInt?] {
        await uint256Calls(
            chain: chain, calls: tokens.map { Multicall3.Call(target: $0, data: ERC20.balanceOf(owner: owner)) }, pool: pool, transport: transport
        )
    }

    /// Chamadas que devolvem um `uint256` (`balanceOf`, `decimals`), em lotes do
    /// Multicall3; sem ele, uma por `eth_call`. `nil` onde a chamada falhou.
    static func uint256Calls(
        chain: Chain, calls: [Multicall3.Call], pool: ProviderPool, transport: ReaderTransport, batch size: Int = Multicall3.maxCallsPerBatch
    ) async -> [BigUInt?] {
        guard !calls.isEmpty else { return [] }
        guard Multicall3.isDeployed(on: chain) else {
            // Rede sem Multicall3 conferido: um `eth_call` por chamada.
            var out: [BigUInt?] = []
            for call in calls {
                out.append(try? await pool.first { provider in
                    let request: StrictJSON = .object([
                        "to": .string(call.target.checksummed), "data": .string(Hex.encode(call.data, prefix: true)),
                    ])
                    let returned = try await EVMReader.call(transport, provider.baseURL, "eth_call", [request, .string("latest")]).hexData("eth_call")
                    do { return try ERC20.decodeUInt256(returned) } catch { throw ReaderError.malformed(field: "eth_call") }
                })
            }
            return out
        }
        let step = max(1, size)
        let batches = stride(from: 0, to: calls.count, by: step).map { Array(calls[$0..<min($0 + step, calls.count)]) }
        // Ate `parallelBatches` lotes ao mesmo tempo: a varredura da lista de tokens tem
        // uma dezena deles, e um atras do outro levava quase 20 s na BNB Chain.
        var results = [[BigUInt?]?](repeating: nil, count: batches.count)
        await withTaskGroup(of: (Int, [BigUInt?]?).self) { group in
            var next = 0
            func launch() {
                let index = next
                let batch = batches[index]
                next += 1
                group.addTask {
                    let amounts: [BigUInt?]? = try? await pool.first { provider in
                        let data = try Multicall3.aggregate3(batch)
                        let request: StrictJSON = .object([
                            "to": .string(Multicall3.address.checksummed), "data": .string(Hex.encode(data, prefix: true)),
                        ])
                        let returned = try await EVMReader.call(transport, provider.baseURL, "eth_call", [request, .string("latest")]).hexData("aggregate3")
                        do { return try Multicall3.decodeBalances(returned, expected: batch.count) } catch { throw ReaderError.malformed(field: "aggregate3") }
                    }
                    return (index, amounts)
                }
            }
            while next < min(parallelBatches, batches.count) { launch() }
            for await (index, amounts) in group {
                results[index] = amounts
                if next < batches.count { launch() }
            }
        }
        return zip(batches, results).flatMap { batch, amounts in amounts ?? Array(repeating: nil, count: batch.count) }
    }

    static let parallelBatches = 4

    // MARK: UTXO

    /// Pelo `UTXOReader`: a mesma lista de provedores, a mesma contingencia e o mesmo
    /// banco por rede da varredura e do envio (Litecoin e Dogecoin tem cinco e quatro
    /// fontes; antes o saldo do Litecoin dependia so do litecoinspace).
    /// O saldo que o aviso de recebimento compara, sem aviso falso (revisoes de 23/10/2026).
    ///
    /// `seen`: o ultimo saldo visto de cada ativo (`Asset.id`) da conta; `seenAddresses`, nas redes
    /// UTXO, o de cada endereco.
    /// - UTXO: `UTXOReader.receiptBalances`, endereco por endereco. O saldo da moeda e o visto mais
    ///   o que mudou nos enderecos que ja tinham valor; um endereco que ganha valor agora entra na
    ///   base sem contar como recebido. `perAddress` volta com o valor de cada um, para guardar.
    /// - Outras redes: a leitura de exibicao (ja sem mempool), e o ativo que mudou, ou que ainda nao
    ///   tem valor visto, e relido num provedor de outro dono (`secondOpinion`). Na subida vale o
    ///   menor, na queda o maior; sem confirmar o sentido, fica o visto. No saldo de partida os
    ///   dois tem de bater. O que fica com o visto, ou sem valor, vai em `unread`. Na Sui, Cardano,
    ///   Polkadot, NEAR e Aptos a segunda leitura sai do mesmo leitor da primeira.
    public func receiptBalance(
        chain: Chain, addresses: [String], salt: UInt64, seen: [String: BigUInt], seenAddresses: [String: UInt64]
    ) async throws -> ChainBalance {
        if chain.family == .utxo {
            let reader = try UTXOReader(chain: chain, transport: utxoTransport)
            let values = try await reader.receiptBalances(addresses: addresses, salt: salt, previous: seenAddresses)
            let native = Asset.native(chain)
            var amount = values.values.reduce(BigUInt()) { $0 + BigUInt($1) }
            if let base = seen[native.id] {
                var up = BigUInt(), down = BigUInt()
                for (address, value) in values {
                    guard let before = seenAddresses[address] else { continue }
                    if value >= before { up = up + BigUInt(value - before) } else { down = down + BigUInt(before - value) }
                }
                amount = (base + up).subtractingReportingUnderflow(down) ?? BigUInt()
            }
            return ChainBalance(
                chainID: chain.id, holdings: [Holding(asset: native, amount: amount)], accountExists: true, unknownTokenCount: 0,
                fetchedAt: .now, perAddress: values
            )
        }
        let first = try await balance(chain: chain, addresses: addresses)
        guard !Self.changed(first, seen: seen).isEmpty else { return first }
        let second = try? await Self.secondOpinion.balance(chain: chain, addresses: addresses)
        return Self.confirmed(first, second: second, seen: seen)
    }

    /// Os ativos lidos (ou ja vistos) cujo valor difere do visto, fora os que nao foram lidos.
    static func changed(_ first: ChainBalance, seen: [String: BigUInt]) -> Set<String> {
        let held = Dictionary(first.holdings.map { ($0.asset.id, $0.amount) }, uniquingKeysWith: { kept, _ in kept })
        return Set(held.keys).union(seen.keys).subtracting(first.unread ?? []).filter { (held[$0] ?? BigUInt()) != seen[$0] }
    }

    /// A regra da segunda opiniao, ativo por ativo, sobre os que mudaram: na subida o menor, na
    /// queda o maior, no saldo de partida os dois iguais; o resto fica com o visto (`unread`).
    static func confirmed(_ first: ChainBalance, second: ChainBalance?, seen: [String: BigUInt]) -> ChainBalance {
        let changed = changed(first, seen: seen)
        guard !changed.isEmpty else { return first }
        var held = Dictionary(first.holdings.map { ($0.asset.id, $0) }, uniquingKeysWith: { kept, _ in kept })
        let firstUnread = Set(first.unread ?? [])
        let secondHeld = Dictionary((second?.holdings ?? []).map { ($0.asset.id, $0) }, uniquingKeysWith: { kept, _ in kept })
        var unread = firstUnread
        for key in changed {
            let mine = held[key]?.amount ?? BigUInt()
            var value: BigUInt?
            if let second, !(second.unread ?? []).contains(key) {
                let other = secondHeld[key]?.amount ?? BigUInt()
                switch seen[key] {
                case nil: value = mine == other ? mine : nil
                case let before? where mine > before: value = min(mine, other) > before ? min(mine, other) : before
                case let before?: value = max(mine, other) < before ? max(mine, other) : before
                }
            }
            guard let value, value != seen[key] || held[key] != nil else {
                // Fica com o visto (ou sem valor no saldo de partida): fora de `holdings`, em `unread`.
                held[key] = nil
                unread.insert(key)
                continue
            }
            if value.isZero {
                held[key] = nil
            } else if let asset = held[key]?.asset ?? secondHeld[key]?.asset {
                held[key] = Holding(asset: asset, amount: value)
            } else {
                held[key] = nil
                unread.insert(key)
            }
        }
        let holdings = first.holdings.compactMap { held[$0.asset.id] } + held.values.filter { holding in !first.holdings.contains { $0.asset.id == holding.asset.id } }
        return ChainBalance(
            chainID: first.chainID, holdings: holdings, accountExists: first.accountExists, unknownTokenCount: first.unknownTokenCount,
            fetchedAt: first.fetchedAt, unlisted: first.unlisted, reservedNative: first.reservedNative, unread: unread.isEmpty ? nil : unread.sorted()
        )
    }

    /// A segunda opiniao do aviso: as mesmas listas de provedores, com o dono que vai na frente de
    /// cada uma passado para o fim. Sem o indexador de tokens: so a lista conferida.
    static let secondOpinion = BalanceService(
        client: .shared, transport: HTTPClient.shared, evm: Endpoints.evm.mapValues(otherFirst), xrpl: otherFirst(Endpoints.xrpl),
        tokenIndex: [:], solana: otherFirst(Endpoints.solana), tron: otherFirst(Endpoints.tron), ton: otherFirst(Endpoints.ton),
        stellar: otherFirst(Endpoints.stellar), listScan: false
    )

    static func otherFirst(_ providers: [ProviderPool.Provider]) -> [ProviderPool.Provider] {
        guard let lead = providers.first?.operatorName else { return providers }
        return providers.filter { $0.operatorName != lead } + providers.filter { $0.operatorName == lead }
    }

    private func utxo(_ chain: Chain, addresses: [String]) async throws -> ChainBalance {
        let reader = try UTXOReader(chain: chain, transport: utxoTransport)
        let total = try await reader.balance(addresses: addresses)
        return ChainBalance(
            chainID: chain.id, holdings: [Holding(asset: .native(chain), amount: BigUInt(total))],
            accountExists: true, unknownTokenCount: 0, fetchedAt: .now
        )
    }

    private var utxoTransport: ChainReaderTransport {
        PacedChainTransport(base: HTTPReaderTransport(client: client), intervals: Endpoints.utxoPacing)
    }

    /// Quais enderecos ja receberam algo: a varredura de gap limit usa isto.
    public func hasHistory(chain: Chain, address: String) async throws -> Bool {
        try await UTXOReader(chain: chain, transport: utxoTransport).isUsed(address)
    }

    // MARK: Solana

    /// SOL, e as contas de token do dono nos dois programas (Token e Token-2022). As
    /// casas decimais vem da propria conta de token na rede. Nome e simbolo dos mints
    /// fora da lista: a conta de metadados da Metaplex de cada um, numa chamada so.
    private func solana(_ address: String, custom: [Asset]) async throws -> ChainBalance {
        let pool = pool("solana", solanaProviders)
        let transport = self.transport
        let lamports: BigUInt = try await pool.first { provider in
            let result = try await EVMReader.call(transport, provider.baseURL, "getBalance", [.string(address), .object(["commitment": .string("confirmed")])])
            return try result.field("value", "getBalance").unsigned("getBalance.value")
        }
        var holdings = [Holding(asset: .native(.solana), amount: lamports)]
        var unknown: [SolanaHeldToken] = []
        for program in [SolanaTokenProgram.token, .token2022] {
            let accounts: [StrictJSON] = (try? await pool.first { provider in
                let result = try await EVMReader.call(transport, provider.baseURL, "getTokenAccountsByOwner", [
                    .string(address), .object(["programId": .string(program.programID.base58)]),
                    .object(["encoding": .string("jsonParsed"), "commitment": .string("confirmed")]),
                ])
                return try result.field("value", "getTokenAccountsByOwner").array("getTokenAccountsByOwner.value")
            }) ?? []
            for held in Self.solanaTokens(accounts) {
                if let asset = TokenRegistry.listed(chainID: Chain.solana.id, kind: .token(contract: held.mint)) {
                    holdings.append(Holding(asset: asset, amount: held.amount))
                } else if let asset = custom.first(where: { $0.kind == .token(contract: held.mint) }) {
                    holdings.append(Holding(asset: asset, amount: held.amount))
                } else {
                    unknown.append(held)
                }
            }
        }
        let names = await solanaMetadata(unknown.map(\.mint), pool: pool)
        let unlisted = unknown.map { held in
            UnlistedHolding.make(
                chain: .solana, kind: .token(contract: held.mint), symbol: names[held.mint]?.symbol ?? "",
                name: names[held.mint]?.name ?? "", decimals: held.decimals, amount: held.amount
            )
        }
        return ChainBalance(
            chainID: "solana", holdings: holdings, accountExists: true, unknownTokenCount: 0, fetchedAt: .now,
            unlisted: UnlistedHolding.sorted(unlisted)
        )
    }

    struct SolanaHeldToken: Equatable {
        let mint: String
        let amount: BigUInt
        let decimals: Int
    }

    /// As contas de token com saldo, da resposta `jsonParsed`. Conta fora do formato e
    /// pulada, nunca vira zero.
    static func solanaTokens(_ accounts: [StrictJSON]) -> [SolanaHeldToken] {
        accounts.compactMap { account in
            guard let info = try? account.field("account", "a").field("data", "a").field("parsed", "a").field("info", "a"),
                  let mint = try? info.field("mint", "info").string("mint"), (try? SolanaPublicKey(base58: mint)) != nil,
                  let tokenAmount = try? info.field("tokenAmount", "info"),
                  let amount = try? tokenAmount.field("amount", "tokenAmount").decimalString("amount"), !amount.isZero,
                  let decimals = try? tokenAmount.field("decimals", "tokenAmount").uint64("decimals"), decimals <= 36
            else { return nil }
            return SolanaHeldToken(mint: mint, amount: amount, decimals: Int(decimals))
        }
    }

    /// Nome e simbolo da Metaplex para cada mint, numa chamada `getMultipleAccounts`. A
    /// conta de metadados e o endereco derivado de ("metadata", programa, mint); a
    /// resposta so vale se o mint gravado nela for o perguntado.
    private func solanaMetadata(_ mints: [String], pool: ProviderPool) async -> [String: (name: String, symbol: String)] {
        let keys: [(mint: SolanaPublicKey, pda: SolanaPublicKey)] = mints.prefix(100).compactMap { text in
            guard let mint = try? SolanaPublicKey(base58: text), let pda = SolanaMetaplex.metadataAddress(mint: mint) else { return nil }
            return (mint, pda)
        }
        guard !keys.isEmpty else { return [:] }
        let transport = self.transport
        let values: [StrictJSON] = (try? await pool.first { provider in
            let result = try await EVMReader.call(transport, provider.baseURL, "getMultipleAccounts", [
                .array(keys.map { .string($0.pda.base58) }), .object(["encoding": .string("base64"), "commitment": .string("confirmed")]),
            ])
            return try result.field("value", "getMultipleAccounts").array("getMultipleAccounts.value")
        }) ?? []
        var out: [String: (name: String, symbol: String)] = [:]
        for (key, value) in zip(keys, values) {
            guard let data = try? value.field("data", "v").array("data").first?.string("data"),
                  let bytes = Data(base64Encoded: data), let parsed = SolanaMetaplex.parse([UInt8](bytes)), parsed.mint == key.mint
            else { continue }
            out[key.mint.base58] = (parsed.name, parsed.symbol)
        }
        return out
    }

    // MARK: XRP Ledger

    /// `account_info` e, com a conta existindo, `account_lines` no mesmo servidor: duas
    /// chamadas, quantos tokens a conta tiver. Linha de confianca so nasce por
    /// `TrustSet` do dono: aqui nada chega sem ele pedir.
    private func xrpl(_ address: String, custom: [Asset]) async throws -> ChainBalance {
        let pool = pool("xrpl", xrplProviders)
        let transport = self.transport
        return try await pool.first { provider in
            let info = try await XRPLReader.call(transport, provider.baseURL, "account_info", [
                "account": .string(address), "ledger_index": .string("validated"),
            ])
            if let error = info.optionalField("error") {
                guard (try? error.string("account_info.error")) == "actNotFound" else { throw HTTPClient.Failure.invalidResponse }
                return ChainBalance(chainID: "xrpl", holdings: [Holding(asset: .native(.xrpl), amount: BigUInt())], accountExists: false, unknownTokenCount: 0, fetchedAt: .now)
            }
            let data = try info.field("account_data", "account_info")
            let drops = try data.field("Balance", "account_info.account_data").decimalString("account_info.account_data.Balance")
            var holdings = [Holding(asset: .native(.xrpl), amount: drops)]
            // A reserva: a base mais o incremento por objeto (linha de confianca, oferta),
            // com os valores do ledger validado no mesmo servidor. Sem server_info, a
            // reserva fica sem dizer (o envio confere de novo antes de assinar).
            let owned = (try? data.field("OwnerCount", "account_info.account_data").uint32("OwnerCount")) ?? 0
            var reserved: BigUInt?
            if let server = try? await XRPLReader.call(transport, provider.baseURL, "server_info", [:]),
               let validated = try? server.field("info", "server_info").field("validated_ledger", "info"),
               let base = try? validated.field("reserve_base_xrp", "v").scaledDecimal("reserve_base_xrp", scale: 6),
               let increment = try? validated.field("reserve_inc_xrp", "v").scaledDecimal("reserve_inc_xrp", scale: 6) {
                reserved = base + increment * BigUInt(owned)
            }
            var unlisted: [UnlistedHolding]?
            if let lines = try? await XRPLReader.call(transport, provider.baseURL, "account_lines", [
                "account": .string(address), "ledger_index": .string("validated"), "limit": .int(400),
            ]) {
                let read = Self.trustLineHoldings(lines, custom: custom)
                holdings += read.holdings
                unlisted = read.unlisted
            }
            return ChainBalance(
                chainID: "xrpl", holdings: holdings, accountExists: true, unknownTokenCount: 0, fetchedAt: .now,
                unlisted: unlisted.map(UnlistedHolding.sorted), reservedNative: reserved
            )
        }
    }

    /// Casas com que a carteira mostra um token do XRP Ledger fora da lista. O ledger
    /// guarda o valor em decimal de ate 15 algarismos, sem casas fixas por token; seis e
    /// o que a lista usa para os tokens dela.
    public static let xrplDisplayDecimals = 6

    /// Os saldos positivos das linhas de confianca: os da lista curada (codigo e emissor
    /// iguais), os das moedas custom e os outros. Saldo negativo e o lado de quem emite,
    /// e nao entra.
    static func trustLineHoldings(_ result: StrictJSON, custom: [Asset] = []) -> (holdings: [Holding], unlisted: [UnlistedHolding]) {
        guard result.optionalField("error") == nil, let lines = try? result.field("lines", "account_lines").array("account_lines.lines") else {
            return ([], [])
        }
        var holdings: [Holding] = []
        var unlisted: [UnlistedHolding] = []
        for line in lines {
            guard let issuer = try? line.field("account", "line").string("line.account"),
                  let code = try? line.field("currency", "line").string("line.currency"),
                  let text = try? line.field("balance", "line").string("line.balance"),
                  let value = try? XRPLDecimal(text), !value.isNegative, !value.isZero
            else { continue }
            let kind = Asset.Kind.issued(code: code, issuer: issuer)
            let known = TokenRegistry.listed(chainID: Chain.xrpl.id, kind: kind) ?? custom.first { asset in
                guard case .issued(let customCode, let customIssuer) = asset.kind else { return false }
                return customIssuer == issuer && XRPLCodeMatcher.same(customCode, code)
            }
            if let asset = known {
                if let amount = value.units(decimals: asset.decimals, roundingUp: false), !amount.isZero {
                    holdings.append(Holding(asset: asset, amount: amount))
                }
                continue
            }
            guard let amount = value.units(decimals: xrplDisplayDecimals, roundingUp: false), !amount.isZero else { continue }
            let symbol = CustomToken.xrplSymbol(code)
            unlisted.append(.make(chain: .xrpl, kind: kind, symbol: symbol, name: symbol, decimals: xrplDisplayDecimals, amount: amount))
        }
        return (holdings, unlisted)
    }

    // MARK: Stellar

    private func stellar(_ address: String, custom: [Asset]) async throws -> ChainBalance {
        let pool = pool("stellar", stellarProviders)
        return try await pool.first { provider in
            let json: StrictJSON
            do {
                json = try await self.getJSON(provider.baseURL.appendingPathComponent("accounts/\(address)"))
            } catch HTTPClient.Failure.status(404) {
                return ChainBalance(chainID: "stellar", holdings: [Holding(asset: .native(.stellar), amount: BigUInt())], accountExists: false, unknownTokenCount: 0, fetchedAt: .now)
            }
            let read = Self.stellarBalances(json, custom: custom)
            return ChainBalance(
                chainID: "stellar", holdings: read.holdings, accountExists: true, unknownTokenCount: 0, fetchedAt: .now,
                unlisted: UnlistedHolding.sorted(read.unlisted), reservedNative: Self.stellarReserve(json)
            )
        }
    }

    /// A reserva da conta na Stellar: (2 + subentradas + patrocinando - patrocinadas) x
    /// 0,5 XLM, mais o XLM preso em ofertas de venda (`selling_liabilities`). A reserva
    /// base de 0,5 XLM e a da rede desde 2019; o envio confere com a da Horizon.
    static func stellarReserve(_ json: StrictJSON) -> BigUInt? {
        func count(_ field: String) -> Int {
            (try? json.field(field, "account").uint32(field)).map(Int.init) ?? 0
        }
        let entries = 2 + count("subentry_count") + count("num_sponsoring") - count("num_sponsored")
        var reserve = BigUInt(5_000_000) * BigUInt(max(entries, 0))
        let native = ((try? json.field("balances", "account").array("balances")) ?? []).first {
            (try? $0.field("asset_type", "b").string("asset_type")) == "native"
        }
        if let text = try? native?.field("selling_liabilities", "b").string("selling_liabilities"), let held = stroops(text) {
            reserve = reserve + held
        }
        return reserve
    }

    /// Os saldos de uma conta da Horizon: XLM primeiro, depois os ativos da lista e as
    /// moedas custom, e os outros a parte. Todo ativo da Stellar tem 7 casas.
    static func stellarBalances(_ json: StrictJSON, custom: [Asset] = []) -> (holdings: [Holding], unlisted: [UnlistedHolding]) {
        var holdings: [Holding] = []
        var unlisted: [UnlistedHolding] = []
        let entries = (try? json.field("balances", "account").array("balances")) ?? []
        for entry in entries {
            guard let text = try? entry.field("balance", "b").string("balance"), let amount = stroops(text) else { continue }
            let type = try? entry.field("asset_type", "b").string("asset_type")
            if type == "native" {
                holdings.insert(Holding(asset: .native(.stellar), amount: amount), at: 0)
                continue
            }
            guard let code = try? entry.field("asset_code", "b").string("asset_code"),
                  let issuer = try? entry.field("asset_issuer", "b").string("asset_issuer"), !amount.isZero
            else { continue }
            let kind = Asset.Kind.issued(code: code, issuer: issuer)
            if let asset = TokenRegistry.tokens.first(where: { $0.chainID == "stellar" && $0.kind == kind }) ?? custom.first(where: { $0.kind == kind }) {
                holdings.append(Holding(asset: asset, amount: amount))
            } else {
                unlisted.append(.make(chain: .stellar, kind: kind, symbol: code, name: code, decimals: 7, amount: amount))
            }
        }
        return (holdings, unlisted)
    }

    /// "12.3456789" para stroops, sem ponto flutuante.
    static func stroops(_ text: String) -> BigUInt? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        guard fraction.count <= 7 else { return nil }
        return BigUInt(decimal: String(parts[0]) + fraction + String(repeating: "0", count: 7 - fraction.count))
    }

    // MARK: Tron

    /// TronGrid: TRX e a lista `trc20` da conta, que traz todo TRC-20 com saldo. Fora da
    /// lista e das moedas custom, nome, simbolo e casas vem do proprio contrato
    /// (`name()`, `symbol()`, `decimals()`), uma vez por sessao. Sem a TronGrid, o no
    /// comum so da o TRX, e as moedas custom sao lidas por `balanceOf`.
    private func tron(_ address: String, custom: [Asset]) async throws -> ChainBalance {
        let pool = pool("tron", tronProviders)
        return try await pool.first { provider in
            if provider.name == "trongrid" {
                let json = try await self.getJSON(provider.baseURL.appendingPathComponent("v1/accounts/\(address)"))
                guard let account = try? json.field("data", "accounts").array("data").first else {
                    return ChainBalance(chainID: "tron", holdings: [Holding(asset: .native(.tron), amount: BigUInt())], accountExists: false, unknownTokenCount: 0, fetchedAt: .now)
                }
                let sun = (try? account.field("balance", "account").unsigned("balance")) ?? BigUInt()
                var holdings = [Holding(asset: .native(.tron), amount: sun)]
                var unknown: [(contract: String, amount: BigUInt)] = []
                for (contract, amount) in Self.trc20Entries(account) {
                    if let asset = TokenRegistry.find(chainID: "tron", contract: contract), contract == Self.contractText(asset) {
                        holdings.append(Holding(asset: asset, amount: amount))
                    } else if let asset = custom.first(where: { $0.kind == .token(contract: contract) }) {
                        holdings.append(Holding(asset: asset, amount: amount))
                    } else {
                        unknown.append((contract, amount))
                    }
                }
                // Nome, simbolo e casas de todos numa chamada (`/v1/trc20/info` da TronGrid);
                // o que faltar, pelo proprio contrato, poucos por vez.
                await self.tronInfo(provider, contracts: unknown.map(\.contract))
                var unlisted: [UnlistedHolding] = []
                var direct = 0
                for entry in unknown.prefix(60) {
                    var facts = await self.cachedTronFacts(entry.contract)
                    if facts == nil, direct < 5 {
                        direct += 1
                        facts = await self.tronFacts(entry.contract)
                    }
                    unlisted.append(.make(
                        chain: .tron, kind: .token(contract: entry.contract), symbol: facts?.symbol ?? "", name: facts?.name ?? "",
                        decimals: facts?.decimals ?? 0, amount: entry.amount
                    ))
                }
                return ChainBalance(
                    chainID: "tron", holdings: holdings, accountExists: true, unknownTokenCount: 0, fetchedAt: .now,
                    unlisted: UnlistedHolding.sorted(unlisted)
                )
            }
            let body: StrictJSON = .object(["address": .string(address), "visible": .bool(true)])
            let json = try await self.postJSON(provider.baseURL.appendingPathComponent("wallet/getaccount"), body)
            let exists = json.optionalField("address") != nil
            let sun = (try? json.field("balance", "account").unsigned("balance")) ?? BigUInt()
            var holdings = [Holding(asset: .native(.tron), amount: sun)]
            if exists, let owner = TronAddress(base58: address) {
                for asset in custom {
                    guard case .token(let contract) = asset.kind,
                          let amount = try? await self.trc20Balance(provider, contract: contract, owner: owner), !amount.isZero
                    else { continue }
                    holdings.append(Holding(asset: asset, amount: amount))
                }
            }
            return ChainBalance(chainID: "tron", holdings: holdings, accountExists: exists, unknownTokenCount: 0, fetchedAt: .now)
        }
    }

    static func contractText(_ asset: Asset) -> String? {
        if case .token(let contract) = asset.kind { return contract }
        return nil
    }

    /// `trc20` da TronGrid: uma lista de objetos de um campo, contrato para saldo em texto.
    static func trc20Entries(_ account: StrictJSON) -> [(contract: String, amount: BigUInt)] {
        let list = (try? account.field("trc20", "account").array("trc20")) ?? []
        return list.compactMap { entry in
            guard let fields = entry.objectValue, fields.count == 1, let (contract, value) = fields.first,
                  TronAddress(base58: contract) != nil, let amount = try? value.decimalString("trc20"), !amount.isZero
            else { return nil }
            return (contract, amount)
        }
    }

    private func cachedTronFacts(_ contract: String) -> (name: String, symbol: String, decimals: Int)? { tronMetadata[contract] }

    /// `/v1/trc20/info?contract_list=` da TronGrid: nome, simbolo e casas de ate 20
    /// contratos por chamada, guardados para a sessao. Falha aqui nao derruba o saldo.
    private func tronInfo(_ provider: ProviderPool.Provider, contracts: [String]) async {
        let missing = contracts.filter { tronMetadata[$0] == nil }
        for start in stride(from: 0, to: min(missing.count, 60), by: 20) {
            let chunk = Array(missing[start..<min(start + 20, missing.count)])
            let url = provider.baseURL.adding(path: "v1/trc20/info").adding(query: [("contract_list", chunk.joined(separator: ","))])
            guard let json = try? await getJSON(url) else { return }
            for (contract, facts) in Self.trc20Info(json) where chunk.contains(contract) { tronMetadata[contract] = facts }
        }
    }

    static func trc20Info(_ json: StrictJSON) -> [(String, (name: String, symbol: String, decimals: Int))] {
        let rows = (try? json.field("data", "info").array("data")) ?? []
        return rows.compactMap { row in
            guard let contract = try? row.field("contract_address", "row").string("contract_address"),
                  let decimals = (try? row.field("decimals", "row").integer("decimals"))?.uint64, decimals <= 36
            else { return nil }
            let name = (try? row.field("name", "row").string("name")) ?? ""
            let symbol = (try? row.field("symbol", "row").string("symbol")) ?? ""
            return (contract, (name, symbol, Int(decimals)))
        }
    }

    /// Nome, simbolo e casas de um TRC-20, pelos nos que nao sao a TronGrid primeiro.
    private func tronFacts(_ contract: String) async -> (name: String, symbol: String, decimals: Int)? {
        if let cached = tronMetadata[contract] { return cached }
        let providers = Endpoints.tronContingency + tronProviders.filter { $0.name != "trongrid" } + tronProviders.filter { $0.name == "trongrid" }
        for provider in providers {
            guard let decimals = try? await tronConstant(provider, contract: contract, selector: "decimals()").flatMap({ BigUInt(bigEndian: $0).uint64 }),
                  decimals <= 36
            else { continue }
            let symbol = (try? await tronConstant(provider, contract: contract, selector: "symbol()")).flatMap { $0.flatMap(CustomToken.decodeABIText) } ?? ""
            let name = (try? await tronConstant(provider, contract: contract, selector: "name()")).flatMap { $0.flatMap(CustomToken.decodeABIText) } ?? ""
            let facts = (name: name, symbol: symbol, decimals: Int(decimals))
            tronMetadata[contract] = facts
            return facts
        }
        return nil
    }

    private func tronConstant(_ provider: ProviderPool.Provider, contract: String, selector: String, parameter: String? = nil) async throws -> [UInt8]? {
        var body: [String: StrictJSON] = [
            "owner_address": .string(contract), "contract_address": .string(contract),
            "function_selector": .string(selector), "visible": .bool(true),
        ]
        if let parameter { body["parameter"] = .string(parameter) }
        let json = try await TronReader.post(transport, provider, "wallet/triggerconstantcontract", body)
        return try TronReader.parseConstantCall(json, field: selector).word
    }

    private func trc20Balance(_ provider: ProviderPool.Provider, contract: String, owner: TronAddress) async throws -> BigUInt {
        guard let word = try await tronConstant(provider, contract: contract, selector: "balanceOf(address)", parameter: Hex.encode(TRC20.addressWord(owner))),
              let value = TRC20.decodeUint256(word)
        else { throw ReaderError.malformed(field: "balanceOf") }
        return value
    }

    // MARK: TON

    /// tonapi: TON e os jettons da conta, com nome, simbolo, casas e a marca de lista
    /// negra da propria tonapi. Sem a tonapi, a toncenter so da o TON.
    private func ton(_ address: String, custom: [Asset]) async throws -> ChainBalance {
        let pool = pool("ton", tonProviders)
        return try await pool.first { provider in
            if provider.name == "tonapi" {
                let json = try await self.getJSON(provider.baseURL.appendingPathComponent("accounts/\(address)"))
                let nano = (try? json.field("balance", "account").integer("balance")) ?? BigUInt()
                let status = (try? json.field("status", "account").string("status")) ?? "nonexist"
                var holdings = [Holding(asset: .native(.ton), amount: nano)]
                var unlisted: [UnlistedHolding]?
                if let jettons = try? await self.getJSON(provider.baseURL.appendingPathComponent("accounts/\(address)/jettons")) {
                    let read = Self.tonJettons(jettons, custom: custom)
                    holdings += read.holdings
                    unlisted = UnlistedHolding.sorted(read.unlisted)
                }
                return ChainBalance(
                    chainID: "ton", holdings: holdings, accountExists: status != "nonexist", unknownTokenCount: 0, fetchedAt: .now,
                    unlisted: unlisted
                )
            }
            var components = URLComponents(url: provider.baseURL.appendingPathComponent("account"), resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "address", value: address)]
            let json = try await self.getJSON(components.url!)
            let nano = (try? json.field("balance", "account").integer("balance")) ?? BigUInt()
            let status = try? json.field("status", "account").string("status")
            return ChainBalance(chainID: "ton", holdings: [Holding(asset: .native(.ton), amount: nano)], accountExists: status != "nonexist", unknownTokenCount: 0, fetchedAt: .now)
        }
    }

    /// `/accounts/{a}/jettons` da tonapi. O mestre vem cru (`0:hex`); a lista e as
    /// moedas custom guardam a forma amigavel, e a comparacao e pelo hash.
    static func tonJettons(_ json: StrictJSON, custom: [Asset] = []) -> (holdings: [Holding], unlisted: [UnlistedHolding]) {
        var holdings: [Holding] = []
        var unlisted: [UnlistedHolding] = []
        let entries = (try? json.field("balances", "jettons").array("balances")) ?? []
        for entry in entries {
            guard let jetton = try? entry.field("jetton", "b"), let master = try? jetton.field("address", "jetton").string("address"),
                  let amount = try? entry.field("balance", "b").decimalString("balance"), !amount.isZero,
                  case .success(let parsed) = TONAddress.parse(master)
            else { continue }
            if let asset = TokenRegistry.tokens.first(where: { $0.chainID == "ton" && TONAddressMatcher.same($0, raw: master) })
                ?? custom.first(where: { TONAddressMatcher.same($0, raw: master) }) {
                holdings.append(Holding(asset: asset, amount: amount))
                continue
            }
            let decimals = (try? jetton.field("decimals", "jetton").integer("decimals")).flatMap(\.uint64).flatMap { $0 <= 36 ? Int($0) : nil } ?? 9
            let symbol = (try? jetton.field("symbol", "jetton").string("symbol")) ?? ""
            let name = (try? jetton.field("name", "jetton").string("name")) ?? ""
            let verification = try? jetton.field("verification", "jetton").string("verification")
            unlisted.append(.make(
                chain: .ton, kind: .token(contract: parsed.address.friendly(bounceable: true)), symbol: symbol, name: name,
                decimals: decimals, amount: amount, flagged: verification == "blacklist"
            ))
        }
        return (holdings, unlisted)
    }
}

/// A tonapi devolve o master do jetton em formato raw (`0:<hex>`); a lista curada e as moedas
/// custom guardam o formato amigavel. A comparacao e do endereco inteiro, workchain e hash: so
/// pelo hash, o mesmo hash noutra workchain passava pelo token da lista (pentest final, C9).
enum TONAddressMatcher {
    static func same(_ asset: Asset, raw: String) -> Bool {
        guard case .token(let friendly) = asset.kind, case .success(let listed) = TONAddress.parse(friendly),
              case .success(let read) = TONAddress.parse(raw)
        else { return false }
        return listed.address == read.address
    }
}

/// O codigo de moeda do XRP Ledger, comparado como a rede compara: o de 3 caracteres e exato,
/// com a caixa ("USD" e "usd" sao moedas diferentes do mesmo emissor); o de 40 hexadecimais sao
/// 20 bytes, e a caixa do hexadecimal nao muda os bytes (pentest final, C8).
enum XRPLCodeMatcher {
    static func same(_ a: String, _ b: String) -> Bool {
        if a.count == 40, b.count == 40 { return a.uppercased() == b.uppercased() }
        return a == b
    }
}

/// O que entra no total da carteira (pentest final, C1). O preco de um token que chegou sozinho
/// vem de uma fonte so, sem piso de liquidez: um token de pool raso, listado, mandado ao dono,
/// aparecia valendo uma fortuna e subia o total. Entram a lista conferida e as moedas nativas, a
/// moeda que o dono adicionou e o token que ele ja usou numa troca ou ordem pelo app. O que so
/// chegou fica com o valor na linha, marcado como estimativa, e fora da soma e da variacao.
public enum WalletTotal {
    public static func counts(_ asset: Asset, traded: Set<String>) -> Bool {
        asset.origin != .discovered || traded.contains(asset.id)
    }

    /// O que uma linha da carteira (a mesma moeda em varias redes) soma no total, posicao por posicao (revisao de
    /// 08/12/2026): a rede que conta entra, e a que so chegou fica de fora. Antes a linha inteira saia quando uma das
    /// redes nao contava. A mesma conta no iPhone e no Android.
    public struct Split: Sendable, Equatable {
        /// O valor das posicoes que contam.
        public let counted: Double
        /// O valor estimado das que ficam de fora, e quantas sao (so as com saldo).
        public let outside: Double
        public let outsidePositions: Int
        /// Nenhuma posicao conta: o valor da linha inteira e estimativa.
        public let allOutside: Bool
    }

    public static func split(_ positions: [(asset: Asset, value: Double)], traded: Set<String>) -> Split {
        var counted = 0.0, outside = 0.0, outsidePositions = 0, any = false
        for position in positions {
            if counts(position.asset, traded: traded) {
                counted += position.value
                any = true
            } else {
                outside += position.value
                if position.value > 0 { outsidePositions += 1 }
            }
        }
        return Split(counted: counted, outside: outside, outsidePositions: outsidePositions, allOutside: !positions.isEmpty && !any)
    }
}

/// Os tokens fora da lista que cada carteira usou numa troca ou ordem pelo app (`Asset.id`), por carteira: o `traded` de
/// `WalletTotal` de cada uma (revisao de 08/12/2026, d). Antes a lista era uma so para o aparelho e cortada em 50: o token
/// trocado na carteira A contava no total da B que so recebeu o mesmo contrato, e o 51o tirava o mais antigo e o total caia
/// sem aviso. O mapa nao tem teto: so cresce com troca que o dono faz, dois ids por troca no maximo. A lista de antes
/// (`tradedAssets`, com nome, casas e logo para as ordens abertas) continua, e o corte dela nao mexe mais no total.
/// A mesma regra no iPhone e no Android.
public enum TradedByWallet {
    public typealias Map = [UUID: Set<String>]

    /// A migracao dos metadados de antes do mapa: cada carteira gravada leva a lista de hoje inteira (nada sai do total de
    /// ninguem na atualizacao). Nil quando o mapa ja existe.
    public static func migrated(_ map: Map?, legacy: [String], wallets: [UUID]) -> Map? {
        guard map == nil else { return nil }
        let ids = Set(legacy)
        return Dictionary(wallets.map { ($0, ids) }, uniquingKeysWith: { first, _ in first })
    }

    /// O que conta no total de `wallet`: os ids dela, e os da lista de antes que nenhuma carteira tem no mapa (gravados por
    /// um caminho que ainda nao diz quem trocou), que valem para todas como antes. Sem o mapa (antes da migracao), a lista
    /// de antes vale para todas.
    public static func ids(for wallet: UUID, map: Map?, legacy: [String]) -> Set<String> {
        guard let map else { return Set(legacy) }
        let attributed = map.values.reduce(into: Set<String>()) { $0.formUnion($1) }
        return (map[wallet] ?? []).union(legacy.filter { !attributed.contains($0) })
    }

    /// `wallet` usou estes ids numa troca ou ordem.
    public static func adding(_ ids: [String], wallet: UUID, to map: Map?) -> Map {
        var out = map ?? [:]
        guard !ids.isEmpty else { return out }
        out[wallet, default: []].formUnion(ids)
        return out
    }

    /// A carteira saiu: a entrada dela sai do mapa, e da lista de antes saem os ids que so ela tinha (sem isso, eles virariam
    /// "de ninguem" e contariam no total das outras). Devolve o mapa e a lista.
    public static func removing(_ wallet: UUID, map: Map?, legacy: [Asset]?) -> (map: Map?, legacy: [Asset]?) {
        guard var map, let mine = map.removeValue(forKey: wallet) else { return (map, legacy) }
        let kept = map.values.reduce(into: Set<String>()) { $0.formUnion($1) }
        let onlyMine = mine.subtracting(kept)
        return (map, legacy.map { list in list.filter { !onlyMine.contains($0.id) } })
    }
}
