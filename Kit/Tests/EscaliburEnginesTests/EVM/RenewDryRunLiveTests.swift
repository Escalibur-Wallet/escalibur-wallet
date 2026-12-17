import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork

/// Ensaio do "Renovar todas" contra as redes de verdade, SO LEITURA (FIX 9e, 17/12/2026). Fora do app: um teste do Kit que so
/// roda com `ESCALIBUR_ENSAIO_ENDERECO` (um endereco EVM). Le as ordens abertas desse endereco com o mesmo codigo do app
/// (`TradeEngine.openOrders`), monta as linhas do lote como o app (`OpenOrderRow.rows`, `RenewBatchPlanner.plan`, a pergunta
/// do par de cada linha), e roda `prepareCancelAll` e `refreshCancelAll` com uma rede que monta e le, mas NUNCA assina nem
/// envia (`DryRunNetwork`: `submit` e `submitCoWCancel` falham o teste). Nao pede nem aceita chave nenhuma; a chave publica
/// (necessaria para o motor conferir a conta) sai da assinatura de uma ordem aberta da CoW do proprio endereco. O endereco
/// nunca e impresso nem gravado ("<endereço>"); as leituras passam pelo `HTTPClient`, que so fala com `AllowedHosts`.
///
///   cd Kit && ESCALIBUR_ENSAIO_ENDERECO=0x... [ESCALIBUR_ENSAIO_REDES=ethereum,arbitrum] [ESCALIBUR_ENSAIO_LIVROS=nas-duas|cow|1inch|todas] \
///     swift test --filter RenewDryRunLiveTests
///
/// O que o ensaio NAO cobre: os registros da 1inch e das gemeas que o app guarda cifrados nos metadados (`OneInchOrderRecord`,
/// `DualLimitTwin`). Sem eles, (1) o par "nas duas" nao se junta numa linha (cada metade vira uma linha sozinha, e o
/// planejador a deixa de fora como `pairHalfAlone` so quando a lista ja liga as duas, o que sem as gemeas nao acontece); (2)
/// a ordem da 1inch so aparece pela lista da API da 1inch (a chave do app, `Segredos.oneInch`; sem ela, nenhuma ordem da
/// 1inch); (3) as trocas em curso (`LimitRenewal`) nao existem, entao nenhuma linha fica de fora por `renewalInProgress` e
/// nenhuma e adotada. O resto (a leitura, o par, o planejador, o cancelamento da CoW e o da 1inch com a base, os tempos) e o
/// mesmo codigo do app.
@Suite("Ensaio do Renovar todas (so leitura)", .enabled(if: ProcessInfo.processInfo.environment["ESCALIBUR_ENSAIO_ENDERECO"] != nil), .serialized)
struct RenewDryRunLiveTests {
    static var env: [String: String] { ProcessInfo.processInfo.environment }

    @Test("Le, monta e remonta o cancelamento sem assinar nem enviar")
    func dryRun() async throws {
        let raw = (Self.env["ESCALIBUR_ENSAIO_ENDERECO"] ?? "").trimmingCharacters(in: .whitespaces)
        let owner = try #require(try? EVMAddress(raw), "ESCALIBUR_ENSAIO_ENDERECO nao e um endereco EVM")
        let chains = Self.chains()
        let options = Self.books()
        let started = Date()
        print("== Ensaio do Renovar todas (só leitura) · <endereço> · redes: \(chains.map(\.id).joined(separator: ",")) ==")

        // 1. As ordens abertas de cada rede, ao mesmo tempo (o mesmo `openOrders` do app). A chave publica da conta sai da
        //    assinatura de uma ordem da CoW do proprio endereco (nenhuma chave e pedida).
        let t0 = Date()
        let publicKey = await Self.recoverPublicKey(owner: owner, chains: chains)
        let reads = await withTaskGroup(of: (String, Result<[OpenOrder], DryRunText>, TimeInterval).self) { group in
            for chain in chains {
                group.addTask {
                    let start = Date()
                    guard let publicKey, let account = Self.account(chain, owner: owner, publicKey: publicKey),
                          let engine = TradeEngines.engine(for: chain) else {
                        return (chain.id, .failure(DryRunText(text: publicKey == nil ? "sem ordem da CoW assinada por este endereço para conferir a conta" : "rede sem motor")), 0)
                    }
                    do {
                        let read = try await engine.openOrders(account: account, includeOneInch: true, twins: [], oneInchRecords: [])
                        return (chain.id, .success(read.orders), Date().timeIntervalSince(start))
                    } catch {
                        return (chain.id, .failure(DryRunText(text: (error as? LocalizedError)?.errorDescription ?? "\(type(of: error))")), Date().timeIntervalSince(start))
                    }
                }
            }
            var out: [String: (Result<[OpenOrder], DryRunText>, TimeInterval)] = [:]
            for await (id, result, time) in group { out[id] = (result, time) }
            return out
        }
        print(String(format: "fase leitura das ordens: %.1f s", Date().timeIntervalSince(t0)))

        var rows: [OpenOrderRow] = []
        var accounts: [String: DerivedAccount] = [:]
        for chain in chains {
            guard let (result, time) = reads[chain.id] else { continue }
            switch result {
            case .failure(let failure):
                print("[\(chain.id)] leitura falhou: \(failure.text)")
            case .success(let orders):
                let cow = orders.filter { $0.venue == LimitOrderVenue.cow }.count
                let one = orders.filter { $0.venue == LimitOrderVenue.oneInch }.count
                print(String(format: "[\(chain.id)] ordens abertas: \(orders.count) (CoW \(cow), 1inch \(one)) · %.1f s", time))
                rows += OpenOrderRow.rows(orders)
                if let publicKey, let account = Self.account(chain, owner: owner, publicKey: publicKey) { accounts[chain.id] = account }
            }
        }

        // 2. A pergunta do par, uma por (rede, venda, compra), 4 ao mesmo tempo, com uma segunda tentativa sem resposta.
        let t1 = Date()
        let support = await Self.pairSupport(rows)
        print(String(format: "fase pergunta do par: %.1f s (%d pares)", Date().timeIntervalSince(t1), Set(rows.map(Self.pairKey)).count))

        for books in options {
            print("-- livros: \(Self.name(books)) --")
            let plan = RenewBatchPlanner.plan(rows: rows, books: books, walletID: UUID(), cold: false, accounts: accounts,
                                              pairSupport: support)
            for chain in chains {
                let network = plan.networks.first { $0.chain.id == chain.id }
                let chainRows = rows.filter { $0.lead.chain.id == chain.id }
                let skipped = plan.skipped.filter { skip in chainRows.contains { $0.id == skip.rowID } }
                print("[\(chain.id)] linhas: \(chainRows.count) · no lote: \(network?.creates.count ?? 0) · de fora: \(skipped.count)")
                for group in RenewBatchDriver.grouped(skipped) {
                    print("[\(chain.id)]   de fora (\(group.reason.rawValue)): \(group.rowIDs.count)")
                }
            }
            try await Self.cancelPhase(plan, owner: owner)
        }
        print(String(format: "total: %.1f s", Date().timeIntervalSince(started)))
    }

    // MARK: O cancelamento montado, sem assinar

    static func cancelPhase(_ plan: RenewBatchPlan, owner: EVMAddress) async throws {
        guard plan.networks.contains(where: { !$0.cowCancels.isEmpty || !$0.oneInchCancels.isEmpty }) else {
            print("nada a cancelar nesta opção")
            return
        }
        let guardrail = DryRunGuard()
        let networks: [any RenewBatchNetwork] = plan.networks.compactMap { network in
            guard let engine = TradeEngines.engine(for: network.chain) else { return nil }
            return DryRunNetwork(inner: EngineRenewBatchNetwork(
                engine: engine, chain: network.chain, account: network.account, oneInchRecords: { [] }, twins: { [] },
                status: { _ in nil }, balance: { nil }, assets: { _ in nil }, backgroundWatch: false), guardrail: guardrail)
        }
        let clock = DryRunClock()
        var deps = RenewBatchDependencies(
            load: { [] }, update: { _ in throw DryRunViolation.wrote },
            sign: { _ in await guardrail.note("sign"); return .cancelled },
            recordNonces: { _, _ in await guardrail.note("recordNonces"); throw DryRunViolation.wrote },
            nonceQueue: { _ in nil }, now: { clock.now() })
        deps.signAll = { _ in await guardrail.note("signAll"); return .cancelled }
        let driver = RenewBatchDriver(walletID: UUID(), deps: deps, networks: networks)

        let t0 = Date()
        let prep = await driver.prepareCancelAll(plan)
        let prepareTime = Date().timeIntervalSince(t0)
        for item in prep.preps {
            let chain = item.network.chain
            let fee = TradeText.tokenAmount(prep.shownFee(chain.id), decimals: chain.nativeDecimals, symbol: chain.nativeSymbol)
            let txs = item.parts.filter { $0.venue == .oneInch }.count
            print("[\(chain.id)] cancelamento montado: CoW \(item.cowCount), 1inch \(item.oneInchCount) (\(txs) tx), taxa até \(fee)")
            let tries = await guardrail.tries(chain.id)
            for part in item.parts where part.venue == .oneInch {
                if let engine = TradeEngines.engine(for: chain) as? EVMTradeEngine,
                   let stored = await engine.services.pendingOneInch.cancel(part.plan.id), let base = stored.base {
                    let head = try? await engine.services.chainState.latestBlockNumber(chain: chain)
                    let back = head.map { $0 > base.number ? " (~\($0 - base.number) blocos atrás)" : "" } ?? ""
                    print("[\(chain.id)]   1inch base: bloco \(base.number)\(back) · montagens: \(tries)")
                } else {
                    print("[\(chain.id)]   1inch base: não lida · montagens: \(tries)")
                }
            }
        }
        for (chain, reason) in prep.failed.sorted(by: { $0.key < $1.key }) { print("[\(chain)] não montou: \(reason)") }
        for chain in prep.nothingToCancel { print("[\(chain)] nada a cancelar (só gêmeas)") }
        print(String(format: "fase montagem do cancelamento: %.1f s", prepareTime))

        // O toque de "Cancelar" depois de 16 s: a remontagem (o que o app faz antes de assinar).
        clock.advance(RenewBatchDriver.refreshAfter + 1)
        let t1 = Date()
        let (fresh, unchanged) = await driver.refreshCancelAll(prep, plan: plan)
        print(String(format: "fase remontagem no toque: %.1f s · revisão igual: %@ · redes: %d", Date().timeIntervalSince(t1),
                     unchanged ? "sim" : "não", fresh.preps.count))
        let violations = await guardrail.violations
        #expect(violations.isEmpty, "o ensaio assinou, gravou ou enviou: \(violations)")
    }

    // MARK: Ajudantes

    static func chains() -> [Chain] {
        let wanted = (env["ESCALIBUR_ENSAIO_REDES"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let limit = Chain.all.filter { $0.family == .evm && (TradeEngines.engine(for: $0)?.supportsLimitOrders ?? false) }
        guard !wanted.isEmpty else { return limit }
        return limit.filter { wanted.contains($0.id.lowercased()) }
    }

    static func books() -> [LimitOrderVenue] {
        switch (env["ESCALIBUR_ENSAIO_LIVROS"] ?? "nas-duas").lowercased() {
        case "cow": return [.cow]
        case "1inch": return [.oneInch]
        case "todas": return [.both, .cow, .oneInch]
        default: return [.both]
        }
    }

    static func name(_ venue: LimitOrderVenue) -> String {
        switch venue { case .cow: "só CoW"; case .oneInch: "só 1inch"; case .both: "nas duas" }
    }

    static func account(_ chain: Chain, owner: EVMAddress, publicKey: [UInt8]) -> DerivedAccount? {
        guard let evm = try? EVMAccount(path: DerivationPath(components: []), publicKey: publicKey), evm.address == owner else { return nil }
        return DerivedAccount(chainID: chain.id, path: DerivationPath(components: []), address: evm.address.checksummed,
                              publicKey: publicKey, accountXPub: nil)
    }

    /// A chave publica do dono pela assinatura EIP-712 de uma ordem dele na CoW (o UID comeca pelo digesto assinado). So
    /// leitura publica; nada e guardado.
    static func recoverPublicKey(owner: EVMAddress, chains: [Chain]) async -> [UInt8]? {
        struct Listed: Decodable { let uid: String; let signature: String?; let signingScheme: String? }
        let client = CoWClient()
        for chain in chains where CoWProtocol.apiNetwork(for: chain) != nil {
            guard let base = try? client.api(chain),
                  let url = try? TradeWire.url(base, "account/\(TradeWire.lower(owner))/orders", [("limit", "50")]),
                  let data = try? await HTTPClient.shared.get(url, timeout: 10),
                  let orders = try? JSONDecoder().decode([Listed].self, from: data) else { continue }
            for order in orders where order.signingScheme == "eip712" {
                guard let uid = Hex.decode(String(order.uid.dropFirst(2))), uid.count == 56,
                      let signature = order.signature.flatMap({ Hex.decode(String($0.dropFirst(2))) }), signature.count == 65,
                      signature[64] == 27 || signature[64] == 28,
                      let key = try? Secp256k1.recover(digest: Array(uid.prefix(32)), compact: Array(signature.prefix(64)),
                                                       recoveryID: signature[64] - 27, compressed: false),
                      (try? EVMAddress(publicKey: key)) == owner else { continue }
                return key
            }
        }
        return nil
    }

    static func pairKey(_ row: OpenOrderRow) -> String {
        "\(row.lead.chain.id)|\(row.lead.sellAssetID.lowercased())|\(row.lead.buyAssetID.lowercased())"
    }

    /// O que a CoW diz do par de cada linha (`limitOrderSupportIfAnswered`), uma pergunta por par, 4 ao mesmo tempo, e uma
    /// segunda tentativa para o par sem resposta.
    static func pairSupport(_ rows: [OpenOrderRow]) async -> [String: LimitOrderPairSupport] {
        var firstRow: [String: OpenOrderRow] = [:]
        for row in rows where firstRow[pairKey(row)] == nil && row.lead.sell != nil && row.lead.buy != nil { firstRow[pairKey(row)] = row }
        let keys = Array(firstRow.keys).sorted()
        let leads = keys.map { firstRow[$0]!.lead }
        let answers = (try? await OrderedReads.run(count: keys.count, width: 4) { index -> LimitOrderPairSupport? in
            let lead = leads[index]
            guard let engine = TradeEngines.engine(for: lead.chain), let sell = lead.sell, let buy = lead.buy else { return nil }
            if let answer = await engine.limitOrderSupportIfAnswered(sell: sell, buy: buy) { return answer }
            return await engine.limitOrderSupportIfAnswered(sell: sell, buy: buy)
        }) ?? []
        var byKey: [String: LimitOrderPairSupport] = [:]
        for (key, answer) in zip(keys, answers) { if let answer { byKey[key] = answer } }
        var out: [String: LimitOrderPairSupport] = [:]
        for row in rows { if let answer = byKey[pairKey(row)] { out[row.id] = answer } }
        return out
    }
}

enum DryRunViolation: Error { case wrote, sent }
struct DryRunText: Error { let text: String }

/// O que o ensaio nunca pode fazer (assinar, gravar, enviar), anotado; e as montagens do cancelamento da 1inch por rede.
actor DryRunGuard {
    private(set) var violations: [String] = []
    private var oneInchPlans: [String: Int] = [:]
    func note(_ what: String) { violations.append(what) }
    func planned(_ chainID: String) { oneInchPlans[chainID, default: 0] += 1 }
    func tries(_ chainID: String) -> Int { oneInchPlans[chainID] ?? 0 }
}

final class DryRunClock: @unchecked Sendable {
    private let lock = NSLock()
    private var offset: TimeInterval = 0
    func now() -> Date { lock.withLock { Date().addingTimeInterval(offset) } }
    func advance(_ seconds: TimeInterval) { lock.withLock { offset += seconds } }
}

/// A rede de verdade para tudo que le e monta; o envio falha o ensaio.
struct DryRunNetwork: RenewBatchNetwork {
    let inner: EngineRenewBatchNetwork
    let guardrail: DryRunGuard
    var chain: Chain { inner.chain }
    var account: DerivedAccount { inner.account }
    var l1PerTransaction: BigUInt { inner.l1PerTransaction }

    func planOneInchCancel(_ orders: [OpenOrder], walletID: UUID, nonceQueue: PendingNonceQueue?) async throws -> SigningPlan {
        await guardrail.planned(chain.id)
        return try await inner.planOneInchCancel(orders, walletID: walletID, nonceQueue: nonceQueue)
    }
    func oneInchCancelReferences(plan: SigningPlan, signed: [SignedTransaction]) async -> [OneInchCancelReference] {
        await guardrail.note("oneInchCancelReferences")
        return []
    }
    func oneInchCancelBaseKnown(_ plan: SigningPlan) async -> Bool { await inner.oneInchCancelBaseKnown(plan) }
    func planCoWCancel(uids: [String], walletID: UUID) async throws -> SigningPlan {
        try await inner.planCoWCancel(uids: uids, walletID: walletID)
    }
    func submitCoWCancel(_ signed: [SignedTransaction], plan: SigningPlan) async -> CoWOffchainCancelOutcome {
        await guardrail.note("submitCoWCancel")
        return .refused("ensaio")
    }
    func submit(_ signed: [SignedTransaction], plan: SigningPlan, stillSameSession: @escaping @Sendable () async -> Bool) async throws -> TradeSubmission {
        await guardrail.note("submit")
        throw DryRunViolation.sent
    }
    func transactionStatus(_ id: String) async -> TransferStatus? { nil }
    func cowOrderState(uid: String) async -> OrderProgress.State? { await inner.cowOrderState(uid: uid) }
    func chainTime() async -> Date? { await inner.chainTime() }
    func replacementState(_ record: LimitRenewal, now: Date) async -> LimitReplacementState { await inner.replacementState(record, now: now) }
    func oneInchCancel(for replacement: LimitRenewal.Replacement) async -> OneInchCancelReference? { await inner.oneInchCancel(for: replacement) }
    func planCreates(_ network: RenewBatchNetworkPlan, walletID: UUID, cowCancels: [String: CoWCancelReference],
                     oneInchCancels: [String: OneInchCancelReference], nonceQueue: PendingNonceQueue?) async -> RenewCreatePlans {
        await inner.planCreates(network, walletID: walletID, cowCancels: cowCancels, oneInchCancels: oneInchCancels, nonceQueue: nonceQueue)
    }
    func nativeBalance() async -> BigUInt? { await inner.nativeBalance() }
    func presence(ids: [String]) async -> OrderPresence { await inner.presence(ids: ids) }
    func asset(id: String) -> Asset? { inner.asset(id: id) }
}
