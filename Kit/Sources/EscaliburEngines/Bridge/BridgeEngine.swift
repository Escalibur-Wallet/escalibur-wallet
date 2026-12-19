import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// Ponte entre redes EVM: USDC pelo CCTP V2 da Circle, ETH e USDT pelo Across; e USDT da
/// Ethereum e da Arbitrum para a Tron pela Legacy Mesh da Tether (docs/seguranca.md 4.12).
///
/// - **Cotacao**: a taxa vem da Iris ou da API do Across, sem endereco do dono; o
///   `BridgeValidator` monta a calldata e aplica os tetos compilados.
/// - **Plano**: o estado das duas redes (implementacoes fixadas, dominio e token local no
///   destino, bloqueio, codigo do dono no destino, saldo, allowance, simulacao em duas
///   fontes) pelo `TradeStateReader`; o `BridgePlanner` monta a autorizacao exata e o
///   deposito.
/// - **Envio**: os bytes assinados, conferidos contra o plano, em ordem de nonce. Na
///   Ethereum, pelos relays com protecao de MEV.
/// - **Andamento**: a chegada so conta com a entrega conferida no destino em dois RPCs
///   (`BridgeArrival`, `EVMReader.verifyIncoming`).
public struct BridgeEngine: Sendable {
    let iris: CircleIrisClient
    let across: AcrossClient
    let state: any BridgeChainReading
    let reader: EVMReader
    let market: MarketService
    let tron: TronReader
    /// A hora em que a validade da cotacao e conferida no plano (`BridgePlanner.planDeposit`). No app, o relogio do
    /// sistema; os testes dao a hora da cotacao deles, para o resultado nao depender de quanto o teste esperou na fila.
    let now: @Sendable () -> Date
    /// Quando a busca da cunhagem de cada ponte rodou (`mintedElsewhere`; re-auditoria de 19/12/2026, N4).
    let mintSearch: BridgeMintSearch

    public static let shared = BridgeEngine()

    public init() {
        self.init(iris: CircleIrisClient(), across: AcrossClient(), state: TradeStateReader(), reader: .shared, market: .shared, tron: .shared)
    }

    init(iris: CircleIrisClient, across: AcrossClient, state: any BridgeChainReading, reader: EVMReader, market: MarketService,
         tron: TronReader = .shared, now: @escaping @Sendable () -> Date = { Date() }, mintSearch: BridgeMintSearch = BridgeMintSearch()) {
        self.now = now
        self.mintSearch = mintSearch
        self.iris = iris
        self.across = across
        self.state = state
        self.reader = reader
        self.market = market
        self.tron = tron
    }

    /// As redes da ponte na v1.
    public static var chains: [Chain] { BridgeAllowlist.chains.map(\.chain) }

    /// Os destinos: as redes de origem e a Tron (so USDT, pela Legacy Mesh da Tether).
    public static var destinations: [Chain] { BridgeAllowlist.destinations.map(\.chain) }

    /// O que a ponte move de `from` para `to`.
    public static func assets(from: Chain, to: Chain) -> [BridgeAsset] {
        guard let source = BridgeAllowlist.chain(from), let destination = BridgeAllowlist.chain(to) else { return [] }
        return BridgeAsset.allCases.filter { $0.available(from: source, to: destination) }
    }

    // MARK: Cotacao

    /// As opcoes da ponte para o pedido: no USDC entre redes com CCTP, a rapida (quando
    /// cabe) e a padrao; no resto (USDC de ou para a BNB, ETH, USDT), o Across. A primeira
    /// e a recomendada.
    public func quotes(_ intent: BridgeIntent, now: Date = .now) async throws -> [ValidatedBridgeQuote] {
        do {
            if BridgeAsset.usesMesh(intent.asset, from: intent.from, to: intent.to) {
                // Tudo do proprio contrato da Tether, em duas fontes; o preco do ETH so diz
                // quanto a taxa de mensagem pesa no valor.
                async let read = state.readMesh(intent: intent, minimum: nil)
                async let price = intent.from.nativeETH ? usdPrice(.eth) : nil
                return [try BridgeValidator.mesh(intent, quote: try await read, nativeUSDPrice: await price, now: now)]
            }
            if BridgeAsset.usesCCTP(intent.asset, from: intent.from, to: intent.to), let source = intent.from.cctp, let destination = intent.to.cctp {
                async let fees = iris.fees(sourceDomain: source.domain, destinationDomain: destination.domain)
                async let allowance = try? iris.fastAllowance()
                let (levels, fast) = (try await fees, await allowance)
                var options = [ValidatedBridgeQuote]()
                if let quick = try? BridgeValidator.cctp(intent, route: .cctpFast, fees: levels, fastAllowance: fast, now: now) {
                    options.append(quick)
                }
                options.append(try BridgeValidator.cctp(intent, route: .cctpStandard, fees: levels, fastAllowance: nil, now: now))
                return options
            }
            guard let fromAcross = intent.from.across, let toAcross = intent.to.across else { throw BridgeRefusal.unsupportedRoute }
            let input = intent.asset.contract(on: intent.from) ?? fromAcross.wrappedNative
            let output = intent.asset.contract(on: intent.to) ?? toAcross.wrappedNative
            async let suggested = across.quote(
                inputToken: input, outputToken: output, originChainID: intent.from.chain.evmChainID ?? 0,
                destinationChainID: intent.to.chain.evmChainID ?? 0, amount: intent.amount
            )
            async let price = usdPrice(intent.asset)
            return [try BridgeValidator.across(intent, quote: try await suggested, usdPrice: await price, now: now)]
        } catch {
            throw BridgeEngineMessages.userFacing(error, .quote, chain: intent.from.chain,
                                                  units: (intent.asset.decimals(on: intent.from), intent.asset.symbol))
        }
    }

    func usdPrice(_ asset: BridgeAsset) async -> TradeDecimal? {
        let id: String
        switch asset {
        case .eth: id = "ethereum"
        case .usdt: id = "tether"
        case .usdc: id = "usd-coin"
        case .wbtc: id = "wrapped-bitcoin"
        }
        guard let price = try? await market.quotes(ids: [id], currency: "usd")[id]?.price, price > 0 else { return nil }
        return TradeDecimal(String(format: "%.6f", price))
    }

    // MARK: Plano

    /// `destination`: a conta da mesma carteira na rede de destino. Tem de ter o mesmo
    /// endereco da origem: a ponte so leva para a propria conta. `coldSigner`: assina a Escalibur Cold, e a revisao nao promete
    /// o resgate do CCTP, que ela ainda nao assina (N3).
    public func plan(
        _ quote: ValidatedBridgeQuote, walletID: UUID, account: DerivedAccount, destination: DerivedAccount,
        nonceQueue: PendingNonceQueue? = nil, coldSigner: Bool = false
    ) async throws -> SigningPlan {
        do {
            let chain = quote.intent.from.chain
            let owner = try EVMEngineSupport.account(account, chain: chain)
            guard owner.address == quote.intent.owner else { throw BridgeRefusal.ownerMismatch }
            if let recipient = quote.intent.tronRecipient {
                // Na Tron, quem recebe e a conta Tron desta carteira, e so com a chave dela no
                // controle: com outra chave nas permissoes, o USDT chegaria e nao sairia.
                guard destination.chainID == Chain.tron.id, TronAddress(base58: destination.address) == recipient else {
                    throw BridgeRefusal.ownerMismatch
                }
                switch try await tron.ownerControl(owner: recipient).verdict {
                case .soleOwner, .notActivated: break
                case .compromised: throw BridgeRefusal.tronAccountNotControlled
                }
            } else {
                let receiver = try EVMEngineSupport.account(destination, chain: quote.intent.to.chain)
                guard receiver.address == quote.intent.owner else { throw BridgeRefusal.ownerMismatch }
            }
            let read = try await state.readBridge(for: quote, localNextNonce: nonceQueue?.nextNonce)
            let applied = read.replacingNetwork(read.network.applying(nonceQueue))
            return try BridgePlanner.planDeposit(walletID: walletID, account: owner, quote: quote, state: applied, now: now(),
                                                 coldSigner: coldSigner)
        } catch {
            throw BridgeEngineMessages.userFacing(error, .plan, chain: quote.intent.from.chain)
        }
    }

    // MARK: Envio

    /// Transmite em ordem de nonce e devolve o hash do deposito (o ultimo).
    public func submit(_ signed: [SignedTransaction], plan: SigningPlan) async throws -> String {
        var refused: Error?
        do {
            guard plan.review.kind == .bridge else { throw EVMEngineFailure.batchMismatch }
            let transactions = plan.transactions.compactMap { $0 as? EVMTransaction }
            guard transactions.count == plan.transactions.count else { throw EVMEngineFailure.batchMismatch }
            let ordered = try EVMEngineSupport.pairs(signed, transactions)
            let route: EVMBroadcastRoute = plan.chain.evmChainID == 1 ? .mevProtected : .publicMempool
            let ids = try await EVMEngineSupport.broadcast(ordered, chain: plan.chain, route: route, reader: reader, firstRefusal: &refused)
            guard let deposit = ids.last else { throw EVMEngineFailure.batchMismatch }
            return deposit
        } catch {
            let message = BridgeEngineMessages.userFacing(error, .submit, chain: plan.chain)
            // A primeira transacao recusada com prova de que nao entra (`provedNotSent`): nada saiu. O resto (tempo esgotado,
            // um operador calado, o erro de gateway, a autorizacao que saiu antes do deposito) pode ter saido.
            // A recusa crua da primeira transacao (`refused`), com o motivo de cada operador: so a que prova que os bytes nao
            // entram apaga o registro (`EVMEngineSupport.provedNotSent`; re-auditoria de 19/12/2026, info iv).
            if EVMEngineSupport.provedNotSent(refused ?? error) { throw BridgeNothingSent(message: message.errorDescription ?? "") }
            throw message
        }
    }

    // MARK: Resgate do CCTP

    /// O plano do resgate de uma ponte do CCTP cuja entrega a Circle deu como falha: a mensagem e a attestation lidas da Iris
    /// agora, o estado do destino em duas fontes, e o `CCTPClaimPlanner` com cada conferencia (docs/seguranca.md 4.12).
    /// `account`: a conta da mesma carteira na rede de destino.
    public func planClaim(_ record: BridgeRecord, walletID: UUID, account: DerivedAccount, nonceQueue: PendingNonceQueue? = nil) async throws
        -> BridgeClaim {
        let chain = record.to?.chain ?? .ethereum
        do {
            guard record.route.isCCTP, record.state == .pending, let destination = record.to, let from = record.from, let source = from.cctp,
                  record.walletID == walletID else { throw BridgeRefusal.claimMismatch }
            let owner = try EVMEngineSupport.account(account, chain: destination.chain)
            guard owner.address == record.ownerAddress else { throw BridgeRefusal.ownerMismatch }
            // O resgate anterior deste registro ainda vivo (pendente, ou recente e ainda desconhecido da rede): o segundo
            // reverteria e custaria o gas (auditoria de 19/12/2026, L2).
            if let previous = record.claimTxHash {
                switch try await reader.status(of: previous, chain: destination.chain) {
                case .pending:
                    throw BridgeRefusal.claimInFlight
                case .notFound:
                    if let sent = record.claimedAt, abs(now().timeIntervalSince(sent)) <= Self.claimGrace { throw BridgeRefusal.claimInFlight }
                case .confirmed, .failed:
                    break
                }
            }
            let attested: CCTPAttested
            do {
                attested = try await iris.attested(sourceDomain: source.domain, burnTxHash: record.depositTxHash)
            } catch CircleIrisError.notFound {
                throw BridgeRefusal.claimNotReady
            }
            guard attested.complete, attested.forward == .failed else { throw BridgeRefusal.claimNotReady }
            let message = try CCTPClaimPlanner.checkedMessage(record, messageBytes: attested.messageBytes, attestation: attested.attestation)
            let read = try await state.readClaim(chain: destination.chain, owner: owner.address, message: message,
                                                 messageBytes: attested.messageBytes, attestation: attested.attestation,
                                                 localNextNonce: nonceQueue?.nextNonce)
            let applied = CCTPClaimState(
                network: read.network.applying(nonceQueue), transmitterImplementation: read.transmitterImplementation,
                messengerImplementation: read.messengerImplementation, nonceUsed: read.nonceUsed,
                ownerHasCode: read.ownerHasCode, simulations: read.simulations, l1DataFee: read.l1DataFee, l1Gas: read.l1Gas
            )
            let plan = try CCTPClaimPlanner.plan(walletID: walletID, account: owner, record: record, messageBytes: attested.messageBytes,
                                                 attestation: attested.attestation, state: applied, now: now())
            return BridgeClaim(recordID: record.id, plan: plan, messageBytes: attested.messageBytes, attestation: attested.attestation)
        } catch {
            throw BridgeEngineMessages.userFacing(error, .plan, chain: chain)
        }
    }

    /// Transmite o resgate e devolve o hash. Na Ethereum, pelos relays com protecao de MEV, como o deposito.
    ///
    /// Antes de transmitir (auditoria de 19/12/2026, L4): o plano e o desta ponte, e o nonce da mensagem segue livre no destino,
    /// lido de novo em duas fontes. O prazo: a tela recusa o plano vencido (`SigningPlan.lifetime`) antes de assinar; aqui, depois
    /// da assinatura, vale o prazo mais a folga de quem digita a passphrase e o PIN (`claimSigningAllowance`; re-auditoria de
    /// 19/12/2026, N1). Qualquer recusa ate aqui e `BridgeNothingSent`: nada saiu.
    public func submitClaim(_ signed: [SignedTransaction], claim: BridgeClaim, record: BridgeRecord) async throws -> String {
        let plan = claim.plan
        do {
            guard CCTPClaimPlanner.matches(plan, record: record, messageBytes: claim.messageBytes, attestation: claim.attestation,
                                           walletID: plan.walletID), let destination = record.to else { throw EVMEngineFailure.batchMismatch }
            guard now().timeIntervalSince(plan.createdAt) <= SigningPlan.lifetime + Self.claimSigningAllowance else {
                throw BridgeRefusal.quoteExpired
            }
            let message = try CCTPClaimPlanner.checkedMessage(record, messageBytes: claim.messageBytes, attestation: claim.attestation)
            guard !(try await state.cctpNonceUsed(chain: destination.chain, nonce: message.nonce)) else { throw BridgeRefusal.alreadyClaimed }
        } catch {
            throw BridgeNothingSent(message: BridgeEngineMessages.claimNotSent(error, chain: plan.chain))
        }
        var refused: Error?
        do {
            let transactions = plan.transactions.compactMap { $0 as? EVMTransaction }
            let ordered = try EVMEngineSupport.pairs(signed, transactions)
            let route: EVMBroadcastRoute = plan.chain.evmChainID == 1 ? .mevProtected : .publicMempool
            let ids = try await EVMEngineSupport.broadcast(ordered, chain: plan.chain, route: route, reader: reader, firstRefusal: &refused)
            guard let hash = ids.last else { throw EVMEngineFailure.batchMismatch }
            return hash
        } catch {
            let message = BridgeEngineMessages.userFacing(error, .submit, chain: plan.chain)
            if EVMEngineSupport.provedNotSent(refused ?? error) { throw BridgeNothingSent(message: message.errorDescription ?? "") }
            throw message
        }
    }

    /// A folga do resgate assinado depois do prazo do plano (N1): ler a revisao, digitar a passphrase e o PIN. Logo depois, o
    /// nonce da mensagem e lido de novo em duas fontes, e e ele que diz se o resgate ainda cunha; o gas e o nonce da conta do
    /// plano velho no maximo atrasam a entrada ou fazem ele ser recusado, sem nada sair do dono.
    static let claimSigningAllowance: TimeInterval = 180

    /// A tela do andamento abriu: a proxima leitura da ponte busca a cunhagem sem esperar o intervalo (N4).
    public func searchMintSoon(_ id: UUID) { mintSearch.reset(id) }

    // MARK: Andamento

    public enum Progress: Sendable, Equatable {
        /// O deposito ainda nao confirmou na origem.
        case depositPending
        /// O deposito reverteu: nada saiu da carteira alem da taxa de rede.
        case depositFailed
        /// Confirmado na origem; a ponte esta trabalhando.
        case inFlight
        /// A entrega da Circle falhou; o USDC queimado so pode ser cunhado para o dono: o resgate (`planClaim`).
        case needsClaim
        /// O resgate do dono saiu e ainda nao foi conferido no destino.
        case claiming
        /// O nonce da mensagem ja aparece usado no destino, mas a cunhagem para o dono nao foi achada e conferida (o recibo com
        /// o MessageReceived desta mensagem e o USDC chegando a conta). Segue acompanhada, nunca vira chegada sozinha, e o dono
        /// pode parar de acompanhar com confirmacao (auditoria de 19/12/2026, M1).
        case mintedUnverified
        /// O deposito nunca entrou na rede, com prova (`depositNeverLeft`): o valor da ponte nao saiu da conta.
        case notSent
        /// A rede nao conhece o deposito ha mais de 30 minutos, e nao ha prova de que ele nao entra mais (registro antigo sem
        /// o nonce, o nonce ainda livre, ou mais de um dia depois do envio). Segue acompanhado; o dono pode parar de
        /// acompanhar com confirmacao (auditoria de 19/12/2026, L8).
        case depositUnknown
        /// Across: o prazo de entrega passou sem relayer; o deposito volta para a conta na origem, o que leva horas.
        case refundPending
        /// Chegou, conferido no destino em dois RPCs.
        case arrived(txHash: String, amount: BigUInt)
        /// O Across devolveu o deposito na origem.
        case refunded(txHash: String)
        /// O destino mostrou uma entrega que nao bate com o que foi assinado.
        case mismatch
    }

    public func progress(_ record: BridgeRecord) async throws -> Progress {
        guard let from = record.from, let to = record.to, let owner = record.ownerAddress else { return .mismatch }
        switch try await reader.status(of: record.depositTxHash, chain: from.chain) {
        case .failed: return .depositFailed
        case .pending: return .depositPending
        case .notFound:
            if await depositNeverLeft(record, from: from, owner: owner) { return .notSent }
            // Sem prova, nunca "nao saiu": passados 30 minutos, o texto diz que nao da para confirmar (L8), e so quando todo
            // operador da rede respondeu sem o hash (`sighting`); dois provedores sem ele nao bastam (re-auditoria, N2c).
            guard now().timeIntervalSince(record.createdAt) > NonceQueuePruning.staleAfter else { return .depositPending }
            let sighting = try? await reader.sighting(record.depositTxHash, chain: from.chain, from: owner.checksummed, nonce: record.depositNonce)
            return sighting == .unknown ? .depositUnknown : .depositPending
        case .confirmed: break
        }

        if record.route == .usdt0 {
            // O `guid` da mensagem sai do recibo do envio na origem (dois RPCs), e a entrega na
            // Tron tem de ter o OFTReceived dele, para a conta Tron, e o Transfer do USDT.
            guard let transfer = record.meshTransfer, let source = from.mesh else { return .mismatch }
            guard let deposit = try await reader.receiptLogs(chain: from.chain, hash: record.depositTxHash) else { return .inFlight }
            guard deposit.success, let guid = BridgeArrival.meshGUID(deposit.logs, transfer: transfer) else { return .mismatch }
            guard let delivery = try await tron.meshDelivery(oft: USDT0Mesh.tronOFT, guid: guid, since: record.createdAt.addingTimeInterval(-600)) else {
                return .inFlight
            }
            guard let amount = BridgeArrival.meshDelivered(delivery.logs, transfer: transfer, guid: guid, sourceEID: source.eid) else {
                return .mismatch
            }
            return .arrived(txHash: delivery.txID, amount: amount)
        }
        if record.route.isCCTP {
            guard let transfer = record.cctpTransfer, let source = from.cctp else { return .mismatch }
            let attested: CCTPAttested
            do {
                attested = try await iris.attested(sourceDomain: source.domain, burnTxHash: record.depositTxHash)
            } catch CircleIrisError.notFound {
                return .inFlight
            }
            guard attested.complete, let message = attested.message else { return .inFlight }
            do {
                try message.check(transfer, sourceMessenger: BridgeAllowlist.tokenMessenger, destinationMessenger: BridgeAllowlist.tokenMessenger)
            } catch {
                return .mismatch
            }
            // O resgate que o dono ja mandou e conferido em qualquer estado da Iris: depois dele ela pode dizer pendente ou nada
            // (auditoria de 19/12/2026, L7). A chegada conferida dele, ou o recibo dele que nao confere, decide ja. Pendente ou
            // recente ("resgatando"), so depois da entrega da Circle: se ela entregou (`.complete`), a chegada conferida dela vale,
            // e o resgate preso reverte sozinho (re-auditoria, info ii).
            let own = try await ownClaim(record, to: to, owner: owner, message: message)
            switch own {
            case .arrived?, .mismatch?: return own ?? .mismatch
            default: break
            }
            switch attested.forward {
            case .pending: return own ?? .inFlight
            case .failed:
                if let own { return own }
                return try await claimProgress(record, to: to, owner: owner, message: message)
            case .complete(let hash):
                let delivered = try await circleDelivery(hash, to: to, owner: owner, message: message)
                switch delivered {
                case .arrived, .mismatch: return delivered
                default: return own ?? delivered
                }
            }
        }

        guard let transfer = record.acrossTransfer else { return .mismatch }
        let status = try await across.status(originChainID: from.chain.evmChainID ?? 0, depositTxHash: record.depositTxHash)
        switch status.state {
        case .pending:
            return .inFlight
        case .expired:
            // O prazo passou sem relayer: o deposito volta na origem, depois do reembolso do Across (horas). So o reembolso
            // conferido na origem vira `refunded`.
            return .refundPending
        case .refunded:
            // So com o reembolso conferido na origem, em dois RPCs.
            guard let hash = status.refundTxHash, let originSpoke = from.across?.spokePool,
                  let refund = try await reader.receiptLogs(chain: from.chain, hash: hash, votes: EVMReader.moneyVotes), refund.success,
                  BridgeArrival.acrossRefunded(refund.logs, transfer: transfer, originSpoke: originSpoke)
            else { return .inFlight }
            return .refunded(txHash: hash)
        case .filled:
            // O deposito do dono, no recibo dele na origem: o `depositId` que a entrega tem
            // de carregar.
            guard let originSpoke = from.across?.spokePool,
                  let deposit = try await reader.receiptLogs(chain: from.chain, hash: record.depositTxHash) else { return .inFlight }
            guard deposit.success, let depositID = BridgeArrival.acrossDepositID(deposit.logs, transfer: transfer, originSpoke: originSpoke) else {
                return .mismatch
            }
            // A entrega e o "devolvido" levam o dono a dar por chegado ou a refazer a ponte: tres recibos (rodada 1 da auditoria 8).
            guard let hash = status.fillTxHash, let receipt = try await reader.receiptLogs(chain: to.chain, hash: hash, votes: EVMReader.moneyVotes) else {
                return .inFlight
            }
            guard receipt.success, let spoke = to.across?.spokePool,
                  BridgeArrival.acrossDelivered(receipt.logs, transfer: transfer, destinationSpoke: spoke, depositID: depositID,
                                                destinationWrappedNative: to.across?.wrappedNative ?? .zero) else {
                return .mismatch
            }
            return .arrived(txHash: hash, amount: transfer.outputAmount)
        }
    }
}

extension BridgeEngine {
    /// Por quanto tempo o resgate transmitido que a rede ainda nao conhece segue como "resgatando": o prazo da fila de nonces
    /// para a transacao EVM que a rede nao conhece (`NonceQueuePruning.staleAfter`). Depois, o resgate e oferecido de novo; o
    /// resgate repetido nao cunha duas vezes (o nonce da mensagem so vale uma vez) e, no pior caso, reverte e custa o gas.
    public static let claimGrace: TimeInterval = NonceQueuePruning.staleAfter

    /// A Circle deu a entrega como falha, e o resgate do dono ja foi lido por quem chama (`progress`, `ownClaim`: nenhum, ou
    /// um que reverteu ou sumiu). O nonce da mensagem ja usado no destino, em duas fontes, so diz que alguma mensagem com esse
    /// nonce foi recebida: o nonce vem da Iris e a queima nao o tem, e uma Iris comprometida podia trocar o nonce por um ja usado
    /// e dar "chegou" sem nada cunhado (auditoria de 19/12/2026, M1). Entao a cunhagem tem de ser achada e conferida como a do
    /// `.complete` (`mintedElsewhere`); sem isso, `.mintedUnverified`, que nunca vira chegada. Nonce livre: o resgate.
    func claimProgress(_ record: BridgeRecord, to: BridgeChain, owner: EVMAddress, message: CCTPMessage) async throws -> Progress {
        if try await state.cctpNonceUsed(chain: to.chain, nonce: message.nonce) {
            return await mintedElsewhere(record, to: to, owner: owner, message: message)
        }
        return .needsClaim
    }

    /// A entrega que a Circle diz ter feito (`.complete`): a cunhagem e a desta mensagem (nonce e origem), e nao uma antiga de
    /// mesmo valor, com o USDC chegando a conta conferido em tres RPCs.
    func circleDelivery(_ hash: String, to: BridgeChain, owner: EVMAddress, message: CCTPMessage) async throws -> Progress {
        guard let minted = try await reader.receiptLogs(chain: to.chain, hash: hash) else { return .inFlight }
        guard minted.success, BridgeArrival.cctpMinted(minted.logs, message: message, transmitter: BridgeAllowlist.messageTransmitter) else {
            return .mismatch
        }
        switch try await reader.verifyIncoming(chain: to.chain, hash: hash, owner: owner, contract: to.usdc, amount: message.mintedAmount) {
        case .confirmed: return .arrived(txHash: hash, amount: message.mintedAmount)
        case .notFound: return .inFlight
        case .mismatch, .unverifiable: return .mismatch
        }
    }

    /// O resgate que o dono mandou (`claimTxHash`): o recibo com o MessageReceived desta mensagem e o USDC chegando a conta,
    /// chegada; pendente, sem recibo ainda (`receiptLogs` nil) ou recente e desconhecido da rede, "resgatando". nil: nao ha
    /// resgate, ele reverteu ou sumiu depois do prazo, e quem chama segue pelo nonce.
    func ownClaim(_ record: BridgeRecord, to: BridgeChain, owner: EVMAddress, message: CCTPMessage) async throws -> Progress? {
        guard let claim = record.claimTxHash else { return nil }
        switch try await reader.status(of: claim, chain: to.chain) {
        case .confirmed:
            guard let minted = try await reader.receiptLogs(chain: to.chain, hash: claim) else { return .claiming }
            guard minted.success else { return nil }
            // O recibo do resgate do dono, com sucesso, sem a cunhagem desta mensagem: nao e o que foi assinado.
            guard BridgeArrival.cctpMinted(minted.logs, message: message, transmitter: BridgeAllowlist.messageTransmitter) else { return .mismatch }
            switch try await reader.verifyIncoming(chain: to.chain, hash: claim, owner: owner, contract: to.usdc, amount: message.mintedAmount) {
            case .confirmed: return .arrived(txHash: claim, amount: message.mintedAmount)
            case .notFound: return .claiming
            case .mismatch, .unverifiable: return .mismatch
            }
        case .pending:
            return .claiming
        case .notFound:
            if let sent = record.claimedAt, abs(now().timeIntervalSince(sent)) <= Self.claimGrace { return .claiming }
            return nil
        case .failed:
            return nil
        }
    }

    /// O nonce usado sem o resgate do dono: a transacao que o usou, achada pelo MessageReceived com este nonce no
    /// MessageTransmitterV2 compilado (`eth_getLogs` nos blocos recentes, duas fontes) ou pelo recebimento de USDC no
    /// historico da conta. O candidato nao decide nada: so vale com o recibo em dois RPCs com o MessageReceived desta
    /// mensagem e o USDC chegando a conta do dono em tres (`cctpMinted` e `verifyIncoming`, como no `.complete`). Sem isso,
    /// `.mintedUnverified`.
    ///
    /// A busca custa caro (ate 10 `eth_getLogs`, o historico, 4 recibos e 4 recebimentos em tres votos) e o acompanhamento le
    /// de 6 em 6 segundos: ela roda de novo so depois do intervalo (`BridgeMintSearch`; re-auditoria de 19/12/2026, N4), e no
    /// meio o resultado dela, `.mintedUnverified`. A tela do andamento aberta pede a busca ja (`searchMintSoon`).
    func mintedElsewhere(_ record: BridgeRecord, to: BridgeChain, owner: EVMAddress, message: CCTPMessage) async -> Progress {
        guard mintSearch.due(record.id, now: now()) else { return .mintedUnverified }
        var candidates = (try? await state.cctpReceiveCandidates(chain: to.chain, nonce: message.nonce)) ?? []
        if let page = try? await reader.history(chain: to.chain, address: owner) {
            let since = record.createdAt.addingTimeInterval(-600)
            candidates += page.items.filter { $0.direction == .received && $0.amount == message.mintedAmount && $0.date >= since }.map(\.hash)
        }
        var seen = Set<String>()
        for hash in candidates.map({ $0.lowercased() }) where hash != record.claimTxHash && seen.insert(hash).inserted {
            guard seen.count <= Self.mintCandidateLimit else { break }
            guard let minted = try? await reader.receiptLogs(chain: to.chain, hash: hash), minted.success,
                  BridgeArrival.cctpMinted(minted.logs, message: message, transmitter: BridgeAllowlist.messageTransmitter),
                  case .confirmed? = try? await reader.verifyIncoming(chain: to.chain, hash: hash, owner: owner, contract: to.usdc,
                                                                     amount: message.mintedAmount)
            else { continue }
            mintSearch.reset(record.id)
            return .arrived(txHash: hash, amount: message.mintedAmount)
        }
        mintSearch.ran(record.id, now: now())
        return .mintedUnverified
    }

    /// Quantos candidatos a cunhagem sao conferidos por leitura.
    static let mintCandidateLimit = 4

    /// O que o dono pode parar de acompanhar, com confirmacao: o andamento que nao fecha sozinho e nao promete nada.
    public static func stopsWithConfirmation(_ progress: Progress?) -> Bool {
        switch progress {
        case .depositUnknown?, .mintedUnverified?: return true
        default: return false
        }
    }

    /// O deposito que a rede nao conhece nunca saiu, com prova, e nao sai mais: o nonce minerado da conta na origem (duas
    /// fontes, no bloco fixado) ja passou do nonce do deposito, e nenhum operador conhece o hash (`EVMReader.sighting`, todos
    /// respondendo). A mesma prova da fila de nonces para a transacao substituida (`NonceQueuePruning.Result.replaced`): so
    /// depois de 30 minutos do envio (propagacao, a rota privada e reorganizacao) e ate um dia (o indice de transacoes dos
    /// nos ainda tem a que entrou).
    ///
    /// O prazo do Across nao prova (auditoria de 19/12/2026, L1): o SpokePool fixado (`_depositV3`, codigo verificado da
    /// implementacao na Ethereum e na Arbitrum) so recusa o `fillDeadline` longe demais no futuro, e limita o atraso pelo
    /// `quoteTimestamp` dentro do `depositQuoteTimeBuffer`, um valor que o dono do contrato muda. O deposito velho pode
    /// entrar. Sem o nonce do deposito (registro antigo), nunca ha prova.
    /// Sem prova, a transacao EVM assinada vale enquanto o numero estiver livre: o registro segue acompanhado, e nunca sai
    /// sozinho.
    func depositNeverLeft(_ record: BridgeRecord, from: BridgeChain, owner: EVMAddress) async -> Bool {
        let age = now().timeIntervalSince(record.createdAt)
        guard age > NonceQueuePruning.staleAfter, age <= NonceQueuePruning.replacedProofWindow else { return false }
        guard let nonce = record.depositNonce,
              let mined = try? await reader.minedNonce(chain: from.chain, account: owner), mined > nonce
        else { return false }
        return (try? await reader.sighting(record.depositTxHash, chain: from.chain, from: owner.checksummed, nonce: nonce)) == .unknown
    }
}

/// Quando a busca da cunhagem de cada ponte rodou sem achar (re-auditoria de 19/12/2026, N4): a primeira roda ja; a seguinte
/// depois de 60 segundos, e as outras de 120 em 120. Na memoria do processo: o app aberto de novo busca ja.
final class BridgeMintSearch: @unchecked Sendable {
    private let lock = NSLock()
    private var runs: [UUID: (at: Date, count: Int)] = [:]

    init() {}

    static func interval(afterRuns count: Int) -> TimeInterval { count <= 1 ? 60 : 120 }

    func due(_ id: UUID, now: Date) -> Bool {
        lock.withLock {
            guard let last = runs[id] else { return true }
            let age = now.timeIntervalSince(last.at)
            return age < 0 || age >= Self.interval(afterRuns: last.count)
        }
    }

    func ran(_ id: UUID, now: Date) { lock.withLock { runs[id] = (now, (runs[id]?.count ?? 0) + 1) } }

    func reset(_ id: UUID) { lock.withLock { runs[id] = nil } }
}

/// O resgate montado: o plano e a mensagem e a attestation que ele leva, para conferir de novo antes de assinar e transmitir.
public struct BridgeClaim: Sendable, Identifiable {
    public var id: UUID { plan.id }
    public let recordID: UUID
    public let plan: SigningPlan
    public let messageBytes: [UInt8]
    public let attestation: [UInt8]
}

/// A transmissao recusada com certeza na primeira transacao: nada saiu da conta. O texto e o da recusa.
public struct BridgeNothingSent: Error, LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
}

extension BridgeChainState {
    func replacingNetwork(_ network: EVMNetworkState) -> BridgeChainState {
        BridgeChainState(
            network: network, token: token, implementations: implementations, destinationDomain: destinationDomain,
            destinationLocalToken: destinationLocalToken, destinationBlacklisted: destinationBlacklisted,
            ownerHasCodeAtDestination: ownerHasCodeAtDestination, simulations: simulations, approveL1DataFee: approveL1DataFee,
            depositL1DataFee: depositL1DataFee, approveL1Gas: approveL1Gas, depositL1Gas: depositL1Gas,
            // A leitura do UsdtOFT na hora do plano vai junto: sem ela o plano da Legacy Mesh recusava sempre, como se o
            // contrato da Tether tivesse mudado o caminho para a Tron (pentest final de 07/12/2026).
            mesh: mesh
        )
    }
}

/// O estado da cadeia que a ponte le (`TradeStateReader`), atras de um protocolo para o teste do plano de ponta a ponta
/// correr sem rede. Nao decide seguranca: o que devolve passa pelo `BridgeValidator` e pelo `BridgePlanner`.
protocol BridgeChainReading: Sendable {
    func readMesh(intent: BridgeIntent, minimum: BigUInt?) async throws -> MeshQuote
    func readBridge(for quote: ValidatedBridgeQuote, localNextNonce: UInt64?) async throws -> BridgeChainState
    func readClaim(chain: Chain, owner: EVMAddress, message: CCTPMessage, messageBytes: [UInt8], attestation: [UInt8],
                   localNextNonce: UInt64?) async throws -> CCTPClaimState
    func cctpNonceUsed(chain: Chain, nonce: [UInt8]) async throws -> Bool
    func cctpReceiveCandidates(chain: Chain, nonce: [UInt8]) async throws -> [String]
}

extension BridgeChainReading {
    func readClaim(chain: Chain, owner: EVMAddress, message: CCTPMessage, messageBytes: [UInt8], attestation: [UInt8],
                   localNextNonce: UInt64?) async throws -> CCTPClaimState {
        throw BridgeRefusal.simulationUnavailable
    }

    func cctpNonceUsed(chain: Chain, nonce: [UInt8]) async throws -> Bool { throw BridgeRefusal.simulationUnavailable }
    func cctpReceiveCandidates(chain: Chain, nonce: [UInt8]) async throws -> [String] { throw BridgeRefusal.simulationUnavailable }
}

extension TradeStateReader: BridgeChainReading {}

/// O texto que a tela mostra quando a ponte recusa ou falha. Toda recusa diz que nada foi
/// assinado.
enum BridgeEngineMessages {
    enum Operation { case quote, plan, submit }

    /// `units`: as casas e o simbolo da moeda movida na origem, para o minimo do Across sair como valor, e nao na menor unidade.
    static func userFacing(_ error: Error, _ operation: Operation, chain: Chain = .ethereum, units: (decimals: Int, symbol: String)? = nil)
        -> SendEngineError {
        if let ready = error as? SendEngineError { return ready }
        if case .belowMinimum(let minimum)? = error as? BridgeRefusal, let units {
            return .message(kitText("Valor abaixo do mínimo desta rota agora: \(EVMEngineText.amount(minimum, decimals: units.decimals, symbol: units.symbol)). Aumente o valor."))
        }
        // O Across diz "valor baixo demais" (HTTP 400 `AMOUNT_TOO_LOW`, ou `isAmountTooLow` na resposta), sem dizer o minimo.
        if (error as? AcrossClientError) == .amountTooLow { return .message(kitText("Valor abaixo do mínimo desta rota. Aumente o valor.")) }
        if let refusal = error as? BridgeRefusal, let message = text(for: refusal, chain: chain) { return .message(message) }
        if let message = EVMEngineMessages.specific(error, chain: chain) { return .message(message) }
        switch operation {
        case .quote: return .message(kitText("Não foi possível cotar a ponte agora. Tente de novo em instantes."))
        case .plan: return .message(kitText("Não foi possível preparar a ponte agora. Nada foi assinado."))
        case .submit: return .message(kitText("A transmissão não foi concluída. Confira a Atividade antes de tentar de novo."))
        }
    }

    /// O resgate assinado que nao saiu porque a conferencia de antes de transmitir recusou (`submitClaim`): o texto diz que
    /// nada foi enviado, e nao "nada foi assinado".
    static func claimNotSent(_ error: Error, chain: Chain) -> String {
        switch error as? BridgeRefusal {
        case .alreadyClaimed?: return text(for: .alreadyClaimed, chain: chain) ?? ""
        case .quoteExpired?: return kitText("Os dados da rede venceram. Confira de novo.")
        default: return kitText("O resgate não saiu. Nada foi enviado.")
        }
    }

    static func text(for refusal: BridgeRefusal, chain: Chain) -> String? {
        let blocked = kitText("Nada foi assinado.")
        switch refusal {
        case .sameChain: return kitText("Escolha uma rede de destino diferente da origem.")
        case .unsupportedRoute: return kitText("A ponte ainda não leva esta moeda entre estas redes.")
        case .zeroAmount: return kitText("Digite um valor.")
        case .aboveBurnLimit(let limit):
            return kitText("O CCTP da Circle leva até \(EVMEngineText.amount(limit, decimals: 6, symbol: "USDC")) por vez. Faça em partes.")
        case .belowMinimum: return kitText("Valor abaixo do mínimo desta rota. Aumente o valor.")
        case .aboveRouteLimit: return kitText("Valor acima do que esta rota do Across aceita agora. Tente um valor menor ou divida em partes.")
        case .fastUnavailable: return kitText("A transferência rápida da Circle está sem limite agora. Use a padrão.")
        case .feeAboveCap: return kitText("A taxa cotada passou do teto da carteira. \(blocked)")
        case .feeTooHigh(let percent): return kitText("A taxa da ponte levaria \(String(format: "%.1f", percent).replacingOccurrences(of: ".", with: NumberStyle.current.decimal))% do valor. Aumente o valor. \(blocked)")
        case .quoteMismatch, .quoteExpired: return kitText("A cotação venceu ou não passou na conferência. Cote de novo. \(blocked)")
        case .ownerMismatch: return kitText("A ponte só leva para a sua própria conta, e o endereço de destino desta carteira é outro. \(blocked)")
        case .missingTokenState: return kitText("Não foi possível ler o saldo agora. \(blocked)")
        case .insufficientTokenBalance: return kitText("Saldo insuficiente para este valor.")
        case .contractHasNoCode: return kitText("O contrato da ponte não respondeu como esperado. \(blocked)")
        case .implementationChanged(let what):
            return kitText("O código do contrato da ponte mudou (\(what)). Por segurança, a ponte fica desligada até a próxima atualização da Escalibur. \(blocked)")
        case .destinationDoesNotMint: return kitText("A rede de destino não confirmou que cunha este USDC. Ponte bloqueada. \(blocked)")
        case .destinationHasCode:
            return kitText("A sua conta na rede de destino tem código instalado (uma delegação ou contrato). Isso pode ser um varredor posto por quem conhece a sua frase. Ponte bloqueada. \(blocked)")
        case .destinationBlacklisted: return kitText("O USDC da rede de destino bloqueou esta conta: a cunhagem falharia. \(blocked)")
        case .simulationUnavailable: return kitText("A simulação de segurança não respondeu em duas fontes agora. \(blocked) Tente de novo em instantes.")
        case .simulationShape, .simulationFailed, .simulationUnexpectedTransfer, .simulationUnexpectedApproval, .simulationSpentWrong,
             .simulationEventMissing:
            return kitText("A simulação mostrou um movimento diferente do que a ponte prometia. Ponte bloqueada. \(blocked)")
        case .recipientMissing: return kitText("A ponte para a Tron leva só para a conta Tron desta carteira, e ela não foi encontrada. \(blocked)")
        case .meshPeerChanged:
            return kitText("O contrato da Tether mudou o caminho para a Tron. Por segurança, a ponte para a Tron fica desligada até a próxima atualização da Escalibur. \(blocked)")
        case .meshNoLiquidity(let available):
            return kitText("A Tether tem só \(EVMEngineText.amount(available, decimals: 6, symbol: "USDT")) disponíveis para a Tron agora. Tente um valor menor ou mais tarde.")
        case .tronAccountNotControlled:
            return kitText("A sua conta na Tron está sob o controle de outra chave: o USDT chegaria lá e não sairia por esta carteira. Ponte bloqueada. \(blocked)")
        case .claimMismatch: return kitText("A mensagem da Circle não confere com a sua ponte. \(blocked)")
        // So o que se sabe: o nonce que a Iris deu aparece usado no destino (M1). Nada foi assinado nem enviado.
        case .alreadyClaimed:
            return kitText("A rede de destino diz que esta mensagem da Circle já foi recebida, e o resgate reverteria. Confira o seu saldo de USDC na rede de destino. Nada foi enviado.")
        case .claimNotReady: return kitText("A Circle ainda não liberou o resgate desta ponte. Tente de novo em instantes. \(blocked)")
        case .claimInFlight:
            return kitText("O resgate anterior desta ponte ainda está a caminho. Espere a rede confirmar antes de tentar de novo. \(blocked)")
        case .plan(let error): return EVMEngineMessages.plan(error, chain: chain)
        }
    }
}
