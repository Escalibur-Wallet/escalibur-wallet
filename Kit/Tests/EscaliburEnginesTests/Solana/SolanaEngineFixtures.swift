import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburChains
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// As respostas gravadas em Fixtures/solana (origem de cada uma no LEIA-ME.txt),
/// lidas pelos mesmos decodificadores do modulo de rede.
enum SolanaEngineFixtures {
    static let toly = key("86xCnPeV69n6t3DnyGvkKobf9FdN2H9oiVDdaMpo2MMY")
    static let exchange = key("5tzFkiKscXHK5ZXCGbXZxdw7gTjjD1mBwuoFbhUvuAi9")
    static let nova = key("5tFUx2GVxip3kMhdwHG1yPGP2gYMzAikagio3GgyLAZZ")
    static let usdcMint = key("EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v")
    static let tolyUSDC = key("9SHQTA66Ekh7ZgMnKWsjxXk6DwXku8przs45E8bcEe38")
    static let exchangeUSDC = key("FzbcyEZ9m8xjtergWgWDq7mfPoHEbboBF791B6cTpzbq")

    static let sol = Asset.native(.solana)
    static let usdc = TokenRegistry.tokens.first { $0.chainID == "solana" && $0.symbol == "USDC" }!
    static let usdt = TokenRegistry.tokens.first { $0.chainID == "solana" && $0.symbol == "USDT" }!

    static func key(_ text: String) -> SolanaPublicKey { try! SolanaPublicKey(base58: text) }

    static func data(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/solana"))
        return try Data(contentsOf: url)
    }

    static func rpc<T: Decodable>(_ name: String, as type: T.Type = T.self) throws -> T {
        try SolanaRPC.decode(try data(name), method: name, as: T.self)
    }

    // MARK: Contas

    /// O que existe em cada endereco gravado, lido pelo parser do leitor.
    static func recordedAccounts() throws -> [SolanaPublicKey: SolanaDestinationAccount] {
        let files: [(String, SolanaPublicKey)] = [
            ("conta-toly", toly), ("conta-exchange", exchange), ("conta-nova", nova), ("conta-usdc-toly", tolyUSDC),
            ("conta-usdc-exchange", exchangeUSDC), ("conta-mint-usdc", usdcMint), ("conta-jupiter", SolanaProgramID.jupiterV6),
        ]
        var accounts = [SolanaPublicKey: SolanaDestinationAccount]()
        for (name, address) in files {
            let value = try rpc(name, as: RPCContextualOptional<RPCAccount>.self).value
            accounts[address] = try SolanaAccountParser.destination(value, address: address)
        }
        return accounts
    }

    static func tokenAccount(_ name: String, address: SolanaPublicKey) throws -> SolanaTokenAccountState {
        let value = try #require(try rpc(name, as: RPCContextualOptional<RPCAccount>.self).value)
        return try SolanaAccountParser.tokenAccount(value, address: address, program: .token)
    }

    static func usdcMintInfo() throws -> SolanaMintInfo {
        try SolanaAccountParser.mint(fromResponse: try data("conta-mint-usdc"), address: usdcMint)
    }

    static func rent(_ name: String) throws -> BigUInt { BigUInt(try rpc(name, as: UInt64.self)) }

    /// O USDC do toly, montado como `SolanaNetworkReader.tokenState` monta.
    static func tolyUSDCState(decimals: UInt8? = nil) throws -> SolanaTokenState {
        let mint = try usdcMintInfo()
        let read = decimals ?? mint.decimals
        return SolanaTokenState(
            mint: usdcMint, program: mint.program, decimals: read, symbol: "USDC", isVerified: Int(read) == usdc.decimals,
            extensions: mint.extensions, source: try tokenAccount("conta-usdc-toly", address: tolyUSDC),
            tokenAccountRentMinimum: try rent("rpc-rent-165")
        )
    }

    // MARK: Estado

    /// O estado gravado (blockhash, altura, rent, prioridade), lido agora: a idade do
    /// estado e o que o planejador confere, e aqui ela e zero.
    static func state(balance: BigUInt, now: Date = .now) throws -> SolanaNetworkState {
        let blockhash = try rpc("rpc-blockhash", as: RPCContextual<RPCBlockhash>.self).value
        let epoch = try rpc("rpc-epoca", as: RPCEpochInfo.self)
        let fees = try rpc("rpc-prioridade", as: [RPCPrioritizationFee].self).map(\.prioritizationFee)
        return SolanaNetworkState(
            recentBlockhash: try SolanaBlockhash(base58: blockhash.blockhash), lastValidBlockHeight: blockhash.lastValidBlockHeight,
            currentBlockHeight: epoch.blockHeight, fetchedAt: now, balance: balance, rentExemptMinimum: try rent("rpc-rent-0"),
            suggestedComputeUnitPrice: SolanaAccountParser.priorityFee(fees, percentile: 75)
        )
    }

    static func recordedBalance() throws -> BigUInt {
        BigUInt(try rpc("rpc-saldo-toly", as: RPCContextual<UInt64>.self).value)
    }

    static func lastValidBlockHeight() throws -> UInt64 {
        try rpc("rpc-blockhash", as: RPCContextual<RPCBlockhash>.self).value.lastValidBlockHeight
    }

    // MARK: Troca

    static func proposal(_ name: String) throws -> SolanaSwapProposal {
        try SolanaSwapProposal.decodeJupiterBuild(try data(name))
    }

    static func tables() throws -> [SolanaAddressLookupTable] {
        struct File: Decodable { let tables: [String: [String]] }
        let file = try JSONDecoder().decode(File.self, from: try data("tabelas"))
        return try file.tables.map { address, keys in
            SolanaAddressLookupTable(address: try SolanaPublicKey(base58: address), addresses: try keys.map { try SolanaPublicKey(base58: $0) })
        }
    }

    static func usdcSwapAsset(decimals: UInt8? = nil) throws -> SolanaSwapAsset {
        let mint = try usdcMintInfo()
        let read = decimals ?? mint.decimals
        return SolanaSwapAsset(mint: usdcMint, program: mint.program, decimals: read, symbol: "USDC", isVerified: Int(read) == usdc.decimals, extensions: mint.extensions)
    }

    // MARK: Historico e status

    static func activity(_ name: String, owner: SolanaPublicKey, status: String = "finalized") throws -> SolanaActivity {
        try #require(try SolanaActivityParser.activity(transactionResponse: try data(name), owner: owner, confirmationStatus: status))
    }

    /// As tres linhas gravadas de `getSignatureStatuses`: finalizada, falha, desconhecida.
    static func statuses() throws -> [SolanaSignatureStatus?] {
        try rpc("rpc-status", as: RPCContextual<[RPCSignatureStatus?]>.self).value.map { $0.map(SolanaSignatureStatus.init) }
    }

    // MARK: Contas do dono

    /// A conta como os metadados guardam: so dado publico.
    static func account(_ key: SolanaPublicKey) -> DerivedAccount {
        DerivedAccount(chainID: Chain.solana.id, path: DefaultPaths.path(for: .solana), address: key.base58, publicKey: key.bytes, accountXPub: nil)
    }

    /// Chave de teste da semente 0x5E repetida, a mesma das propostas gravadas da
    /// Jupiter. So existe nos testes, para assinar como o EscaliburKeys assinaria e
    /// reler o resultado.
    static func testSeed() -> SecureBytes {
        let seed = SecureBytes(capacity: 32)
        seed.replaceAll(with: [UInt8](repeating: 0x5E, count: 32))
        return seed
    }

    static func testKey() throws -> SolanaPublicKey {
        let seed = testSeed()
        defer { seed.wipe() }
        return try SolanaPublicKey(bytes: try Ed25519.publicKey(of: seed))
    }

    static func sign(_ plan: SigningPlan) throws -> SignedTransaction {
        let transaction = try #require(plan.transactions.first as? SolanaTransaction)
        let request = try #require(transaction.signingRequests.first)
        let seed = testSeed()
        defer { seed.wipe() }
        // Como o assinador do app (Signer.swift, `hedged: true`): no Android a Ed25519 da BoringSSL e deterministica, e dois
        // envios iguais davam a mesma assinatura e o mesmo id, um acompanhamento caindo no estado do outro (11/12/2026). No
        // iPhone o CryptoKit ja sorteia, e nada muda.
        let signature = try Ed25519.sign(request.payload, seed: seed, hedged: true)
        return try transaction.assemble(with: [ProducedSignature(bytes: signature)])
    }
}

/// A rede gravada: responde com as fixtures e entrega a montagem aos planejadores de
/// verdade (`SolanaPlanner`, `SolanaSwapPlanner`), na mesma ordem do
/// `SolanaPlanningService`. Registra o que o motor pediu, para o teste conferir.
actor RecordedSolanaNetwork: SolanaEngineNetwork {
    private typealias F = SolanaEngineFixtures

    var accounts: [SolanaPublicKey: SolanaDestinationAccount]
    var balance: BigUInt
    var tokenStates: [SolanaPublicKey: SolanaTokenState] = [:]
    var swapAssets: [SolanaPublicKey: SolanaSwapAsset] = [:]
    var swapAccountsValue: SolanaSwapAccounts?
    var proposals: [String: SolanaSwapProposal] = [:]
    /// Propostas que o plano recebe antes das gravadas, uma por pedido.
    var planProposals: [SolanaSwapProposal] = []
    var tables: [SolanaAddressLookupTable] = []
    /// Na primeira proposta, as tabelas chegam vazias: a mensagem nao cabe num pacote.
    var tablesTooSmallOnFirstProposal = false
    var recentStatuses: [String: SolanaSignatureStatus] = [:]
    var historyStatuses: [String: SolanaSignatureStatus] = [:]
    var statusFails = false
    var height: UInt64 = 0
    var sendError: (any Error)?
    var activities: [SolanaActivity] = []
    /// A conta de nonce da Escalibur (Escalibur Cold); nil = ainda nao criada.
    var nonce: SolanaBlockhash?
    /// O endereco da conta de nonce so com SOL recebido (sem dados), quando `nonce` e nil.
    var nonceBalance: UInt64?

    private(set) var sent: [SignedTransaction] = []
    private(set) var plannedLamports: [BigUInt] = []
    private(set) var shownMinimums: [BigUInt] = []
    private(set) var references: [TradeMarketReference] = []
    private(set) var requestedRouteLimits: [Int?] = []
    private(set) var statusQueries: [Bool] = []

    init(balance: BigUInt) throws {
        self.accounts = try F.recordedAccounts()
        self.balance = balance
    }

    // MARK: Ajustes do teste

    func setBalance(_ value: BigUInt) { balance = value }
    func setAccount(_ address: SolanaPublicKey, _ account: SolanaDestinationAccount) { accounts[address] = account }
    func setTokenState(_ state: SolanaTokenState) { tokenStates[state.mint] = state }
    func setSwapAsset(_ asset: SolanaSwapAsset) { swapAssets[asset.mint] = asset }
    func setSwapAccounts(_ value: SolanaSwapAccounts) { swapAccountsValue = value }
    func setProposal(_ proposal: SolanaSwapProposal) { proposals[Self.pair(proposal.inputMint, proposal.outputMint)] = proposal }
    func queuePlanProposals(_ value: [SolanaSwapProposal]) { planProposals = value }
    func setTables(_ value: [SolanaAddressLookupTable]) { tables = value }
    func setTablesTooSmallOnFirstProposal() { tablesTooSmallOnFirstProposal = true }
    func setStatus(_ id: String, recent: SolanaSignatureStatus?, history: SolanaSignatureStatus?) {
        recentStatuses[id] = recent
        historyStatuses[id] = history
    }
    func setStatusFails(_ value: Bool) { statusFails = value }
    func setHeight(_ value: UInt64) { height = value }
    func setSendError(_ error: (any Error)?) { sendError = error }
    func setActivities(_ value: [SolanaActivity]) { activities = value }
    func setNonce(_ value: SolanaBlockhash?) { nonce = value }
    func setNonceBalance(_ value: UInt64?) { nonceBalance = value }

    static func pair(_ sell: SolanaPublicKey, _ buy: SolanaPublicKey) -> String { sell.base58 + ">" + buy.base58 }

    // MARK: Leitura

    func destinationAccount(_ address: SolanaPublicKey) async throws -> SolanaDestinationAccount {
        accounts[address] ?? .nonexistent
    }

    func destinationTokenAccount(owner: SolanaPublicKey, mint: SolanaPublicKey, program: SolanaTokenProgram) async throws -> SolanaDestinationTokenAccount {
        let ata = try SolanaAssociatedToken.address(owner: owner, mint: mint, tokenProgram: program)
        guard case .tokenAccount(let state) = accounts[ata] else { return .missing }
        return .existing(state)
    }

    func emptyAccountRentMinimum() async throws -> BigUInt { try F.rent("rpc-rent-0") }

    func networkState(owner: SolanaPublicKey, writableAccounts: [SolanaPublicKey]) async throws -> SolanaNetworkState {
        try F.state(balance: balance)
    }

    func tokenState(owner: SolanaPublicKey, mint: SolanaPublicKey) async throws -> SolanaTokenState {
        guard let state = tokenStates[mint] else { throw SolanaAccountParseError.notATokenAccount }
        return state
    }

    func escaliburNonce(owner: SolanaPublicKey) async throws -> SolanaEscaliburNonce {
        if let nonce { return .ready(nonce) }
        return nonceBalance.map { .funded(lamports: $0) } ?? .missing
    }

    // MARK: Envio

    func planSendSOL(walletID: UUID, owner: SolanaOwner, to destination: String, lamports: BigUInt, durableNonce: SolanaBlockhash?) async throws -> SigningPlan {
        plannedLamports.append(lamports)
        let account = (try? SolanaPublicKey(base58: destination)).flatMap { accounts[$0] } ?? .nonexistent
        return try SolanaPlanner.planSendSOL(
            walletID: walletID, owner: owner, to: destination, lamports: lamports, destination: account,
            network: try F.state(balance: balance).withDurableNonce(durableNonce)
        )
    }

    func planPrepareNonce(walletID: UUID, owner: SolanaOwner, existing: UInt64?) async throws -> SigningPlan {
        try SolanaPlanner.planPrepareNonce(walletID: walletID, owner: owner, deposit: 1_447_680, existing: existing, network: try F.state(balance: balance))
    }

    func planSendToken(
        walletID: UUID, owner: SolanaOwner, to destination: String, mint: SolanaPublicKey, amount: BigUInt, durableNonce: SolanaBlockhash?
    ) async throws -> SigningPlan {
        let token = try await tokenState(owner: owner.publicKey, mint: mint)
        let key = try? SolanaPublicKey(base58: destination)
        let account = key.flatMap { accounts[$0] } ?? .nonexistent
        var tokenAccount = SolanaDestinationTokenAccount.missing
        if let key, key.isOnCurve {
            switch account {
            case .nonexistent, .system: tokenAccount = try await destinationTokenAccount(owner: key, mint: mint, program: token.program)
            case .tokenAccount, .programOwned: break
            }
        }
        return try SolanaPlanner.planSendToken(
            walletID: walletID, owner: owner, to: destination, amount: amount, token: token, destination: account,
            destinationTokenAccount: tokenAccount, network: try F.state(balance: balance).withDurableNonce(durableNonce)
        )
    }

    // MARK: Troca

    func swapAsset(mint: SolanaPublicKey) async throws -> SolanaSwapAsset {
        if mint == SolanaWrappedSOL.mint { return .sol }
        guard let asset = swapAssets[mint] else { throw SolanaAccountParseError.notAMint(owner: "") }
        return asset
    }

    func swapAccounts(owner: SolanaPublicKey, sell: SolanaSwapAsset, buy: SolanaSwapAsset) async throws -> SolanaSwapAccounts {
        guard let value = swapAccountsValue else { throw SolanaAccountParseError.notATokenAccount }
        return value
    }

    /// Cotacoes pedidas ao `/quote` (sem o dono). A gravada e a da proposta do par, sem as instrucoes.
    var quoteRequests = 0
    func swapQuote(sellMint: SolanaPublicKey, buyMint: SolanaPublicKey, amount: UInt64, slippageBps: UInt16) async throws -> SolanaSwapQuote {
        quoteRequests += 1
        guard let p = proposals[Self.pair(sellMint, buyMint)] else { throw SolanaSwapProposalError.malformed("sem gravacao") }
        return SolanaSwapQuote(
            inputMint: p.inputMint, outputMint: p.outputMint, inAmount: p.inAmount, outAmount: p.outAmount,
            otherAmountThreshold: p.otherAmountThreshold, slippageBps: p.slippageBps, platformFeeBps: nil, priceImpactPercent: p.priceImpactPercent
        )
    }

    func swapProposal(
        sellMint: SolanaPublicKey, buyMint: SolanaPublicKey, amount: UInt64, slippageBps: UInt16, taker: SolanaPublicKey, maxAccounts: Int?
    ) async throws -> SolanaSwapProposal {
        requestedRouteLimits.append(maxAccounts)
        guard let proposal = proposals[Self.pair(sellMint, buyMint)] else { throw SolanaSwapProposalError.malformed("sem gravacao") }
        return proposal
    }

    /// Tabela sem gravacao responde como o leitor sem dois RPCs concordando.
    func lookupTables(_ addresses: [SolanaPublicKey]) async throws -> [SolanaAddressLookupTable] {
        try addresses.map { address in
            guard let table = tables.first(where: { $0.address == address }) else { throw ConsensusFailure(answers: 1) }
            if tablesTooSmallOnFirstProposal && requestedRouteLimits.count == 1 { return SolanaAddressLookupTable(address: address, addresses: []) }
            return table
        }
    }

    /// O estado de antes das contas gravaveis da rota: de pool (de outro programa), salvo as trocadas pelo teste.
    var routeAccountOverrides: [SolanaPublicKey: SolanaAccountSnapshot] = [:]
    var routeAccountsFail = false
    func setRouteAccount(_ snapshot: SolanaAccountSnapshot) { routeAccountOverrides[snapshot.address] = snapshot }
    func setRouteAccountsFail(_ value: Bool) { routeAccountsFail = value }

    func routeAccounts(_ addresses: [SolanaPublicKey]) async throws -> [SolanaAccountSnapshot] {
        if routeAccountsFail { throw ConsensusFailure(answers: 1) }
        return addresses.map {
            routeAccountOverrides[$0] ?? SolanaAccountSnapshot(address: $0, exists: true, lamports: 1_000_000, programOwner: SolanaProgramID.jupiterV6)
        }
    }

    func planSwap(
        walletID: UUID, owner: SolanaOwner, sellMint: SolanaPublicKey, buyMint: SolanaPublicKey, amountIn: BigUInt, slippageBps: UInt16,
        minimumOutShown: BigUInt, reference: TradeMarketReference, acceptedBelowMarketBps: Int?
    ) async throws -> SigningPlan {
        shownMinimums.append(minimumOutShown)
        references.append(reference)
        let intent = SolanaSwapIntent(
            sell: try await swapAsset(mint: sellMint), buy: try await swapAsset(mint: buyMint), amountIn: amountIn, slippageBps: slippageBps,
            minimumOutShown: minimumOutShown, reference: reference, acceptedBelowMarketBps: acceptedBelowMarketBps
        )
        // O mesmo caminho do `SolanaPlanningService.planSwap`: proposta com o dono, tabelas e estado de antes
        // em duas fontes, rascunho e, se nao couber num pacote ou mexer em outra conta do dono, rota menor.
        guard let accounts = swapAccountsValue else { throw SolanaSwapProposalError.malformed("sem gravacao") }
        var lastError: Error = SolanaSwapError.plan(.transactionTooLarge(0))
        for maxAccounts in SolanaTradeEngine.routeAccountLimits {
            let proposal: SolanaSwapProposal
            if planProposals.isEmpty {
                proposal = try await swapProposal(
                    sellMint: sellMint, buyMint: buyMint, amount: amountIn.uint64 ?? 0, slippageBps: slippageBps, taker: owner.publicKey,
                    maxAccounts: maxAccounts
                )
            } else {
                requestedRouteLimits.append(maxAccounts)
                proposal = planProposals.removeFirst()
            }
            let tables = try await lookupTables(proposal.lookupTableAddresses)
            let writable = proposal.swapInstruction.accounts.filter(\.isWritable).map(\.publicKey)
            do {
                let draft = try SolanaSwapPlanner.draft(
                    walletID: walletID, owner: owner, intent: intent, proposal: proposal, lookupTables: tables, accounts: accounts,
                    routeAccounts: try await routeAccounts(writable), network: try F.state(balance: balance)
                )
                return try SolanaSwapPlanner.plan(draft, simulations: Self.both(Self.honestSimulation(draft)))
            } catch SolanaSwapError.plan(.transactionTooLarge(let size)) {
                lastError = SolanaSwapError.plan(.transactionTooLarge(size))
            } catch SolanaSwapError.routeWritesOtherOwnerAccount(let address) {
                lastError = SolanaSwapError.routeWritesOtherOwnerAccount(address)
            }
        }
        throw lastError
    }

    /// Uma simulacao que mostra exatamente o que a rota promete nas contas do dono.
    static func honestSimulation(_ draft: SolanaSwapDraft) -> SolanaSimulationOutcome {
        let owner = draft.owner.publicKey
        let intent = draft.intent
        let minimum = draft.route.minimumOut
        var lamports = draft.network.balance.uint64! - SolanaLimits.lamportsPerSignature
        if intent.sell.isNativeSOL { lamports -= intent.amountIn.uint64! }
        if intent.buy.isNativeSOL { lamports += minimum }
        var accounts = [SolanaAccountSnapshot(address: owner, exists: true, lamports: lamports, programOwner: SolanaProgramID.system)]
        if let source = draft.accounts.source {
            accounts.append(SolanaAccountSnapshot(
                address: source.address, exists: true, lamports: 2_039_280, programOwner: SolanaProgramID.token,
                tokenMint: intent.sell.mint, tokenOwner: owner, tokenAmount: source.amount.uint64! - intent.amountIn.uint64!
            ))
        }
        if !intent.buy.isNativeSOL {
            var previous: UInt64 = 0
            if case .existing(let state) = draft.accounts.destination { previous = state.amount.uint64! }
            accounts.append(SolanaAccountSnapshot(
                address: draft.destinationAccount, exists: true, lamports: 2_039_280, programOwner: SolanaProgramID.token,
                tokenMint: intent.buy.mint, tokenOwner: owner, tokenAmount: previous + minimum
            ))
        }
        // As contas que a rota pode gravar, que a simulacao tambem devolve (S1): contas de pool, de outro programa.
        let known = accounts.map(\.address) + draft.accounts.guarded.map(\.address)
        accounts += draft.simulationAccounts.filter { !known.contains($0) }.map {
            SolanaAccountSnapshot(address: $0, exists: true, lamports: 1_000_000, programOwner: SolanaProgramID.jupiterV6)
        }
        return SolanaSimulationOutcome(error: nil, unitsConsumed: 150_000, accounts: accounts)
    }

    /// A mesma simulacao de dois provedores, como o `simulateOnTwo` entrega.
    static func both(_ outcome: SolanaSimulationOutcome) -> [SolanaSimulationOutcome] {
        ["publicnode", "solana"].map {
            SolanaSimulationOutcome(error: outcome.error, unitsConsumed: outcome.unitsConsumed, accounts: outcome.accounts, logs: outcome.logs, source: $0)
        }
    }

    // MARK: Transmissao

    func send(_ signed: SignedTransaction) async throws -> SolanaBroadcastReceipt {
        sent.append(signed)
        if let sendError { throw sendError }
        return SolanaBroadcastReceipt(signature: signed.id, acceptedBy: ["gravado"], rejections: [:])
    }

    /// Os dois provedores sorteados: o primeiro com o status gravado; o segundo igual, salvo ajuste (`setSecondRecent`).
    func signatureStatuses(_ signature: String, searchHistory: Bool) async throws -> [SolanaSignatureStatus?] {
        statusQueries.append(searchHistory)
        if statusFails { throw HTTPClient.Failure.timeout }
        let first = searchHistory ? (historyStatuses[signature] ?? recentStatuses[signature]) : recentStatuses[signature]
        if let second = secondRecent[signature] { return [first, second] }
        return [first, first]
    }

    /// O que o segundo provedor sorteado diz no status recente, quando difere do primeiro (`.some(nil)`: nao conhece).
    var secondRecent: [String: SolanaSignatureStatus?] = [:]
    func setSecondRecent(_ id: String, _ status: SolanaSignatureStatus?) { secondRecent[id] = .some(status) }

    /// `isBlockhashValid` de cada dono; sem ajuste, o blockhash ja nao vale em nenhum dos tres.
    var blockhashValid: [Bool] = [false, false, false]
    private(set) var blockhashQueries: [SolanaBlockhash] = []
    func setBlockhashValid(_ value: [Bool]) { blockhashValid = value }

    /// O slot em que o leitor diz ter lido o blockhash do plano, e os que o acompanhamento passou a `blockhashValidity`.
    var readSlot: UInt64? = 7
    private(set) var validityReadSlots: [UInt64?] = []
    func setReadSlot(_ value: UInt64?) { readSlot = value }
    func blockhashReadSlot(_ blockhash: SolanaBlockhash) async -> UInt64? { readSlot }

    func blockhashValidity(_ blockhash: SolanaBlockhash, readSlot: UInt64?) async throws -> [Bool] {
        blockhashQueries.append(blockhash)
        validityReadSlots.append(readSlot)
        if statusFails { throw HTTPClient.Failure.timeout }
        guard blockhashValid.count >= 2 else { throw ConsensusFailure(answers: blockhashValid.count) }
        return blockhashValid
    }

    func blockHeight() async throws -> UInt64 { height }

    /// A altura finalizada de cada um dos dois provedores; sem ajuste, a mesma altura.
    var finalized: [UInt64]?
    /// O historico do segundo provedor, quando difere do primeiro.
    var secondHistory: [String: SolanaSignatureStatus] = [:]

    func setFinalized(_ value: [UInt64]?) { finalized = value }
    func setSecondHistory(_ id: String, _ status: SolanaSignatureStatus?) { secondHistory[id] = status }

    func finalizedBlockHeights() async throws -> [UInt64] {
        if statusFails { throw HTTPClient.Failure.timeout }
        return finalized ?? [height, height]
    }

    func historyStatuses(_ signature: String) async throws -> [SolanaSignatureStatus?] {
        if statusFails { throw HTTPClient.Failure.timeout }
        let first = historyStatuses[signature] ?? recentStatuses[signature]
        return [first, secondHistory[signature] ?? first]
    }

    // MARK: Historico

    func recentActivity(owner: SolanaPublicKey, limit: Int) async throws -> [SolanaActivity] { Array(activities.prefix(limit)) }
}
