import EscaliburChains
import EscaliburCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import EscaliburNetwork

/// Against the real 1inch Orderbook API. Only with ESCALIBUR_ONEINCH_LIVE=1, so the normal suite and the
/// verifier never touch the network.
///
/// Proves that the API accepts the exact orders the wallet builds (solo, and the sibling of a CoW order
/// with the "CoW not filled" predicate), and that what the API returns passes the wallet's own checks.
/// **No funds involved**: the maker is a fresh random key with no balance and no allowance, so the orders
/// can never fill. The CoW order of the dual plan is only built for its UID; it is never sent.
///
/// The API key is read at run time from ~/.config/escalibur/segredos.json (field `oneinch`) and only goes
/// in the Authorization header; it is never printed or stored. At most 12 requests to 1inch, no retries.
@Suite("1inch orderbook live", .enabled(if: ProcessInfo.processInfo.environment["ESCALIBUR_ONEINCH_LIVE"] == "1"), .serialized, .oneInchOn)
struct OneInchLiveTests {
    static let usdc = EVMToken(chain: .base, contract: try! EVMAddress("0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"), symbol: "USDC", decimals: 6)
    static let weth = EVMToken(chain: .base, contract: try! EVMAddress("0x4200000000000000000000000000000000000006"), symbol: "WETH", decimals: 18)
    /// 1 USDC.
    static let amount = BigUInt(1_000_000)

    static func apiKey() throws -> String {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/escalibur/segredos.json")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        if let key = json?["oneinch"] as? String, !key.isEmpty { return key }
        if let part = json?["oneinch"] as? [String: String], let pad = part["pad"].flatMap(Hex.decode),
           let cipher = part["cifra"].flatMap(Hex.decode), pad.count == cipher.count,
           let key = String(bytes: zip(pad, cipher).map { $0 ^ $1 }, encoding: .utf8) { return key }
        throw CocoaError(.fileReadCorruptFile)
    }

    /// Counts every request that reaches 1inch, so the run stays inside the budget.
    final class Budget: @unchecked Sendable {
        private(set) var used = 0
        let limit = 12
        func spend(_ what: String) {
            used += 1
            print("[1inch-live] request \(used)/\(limit): \(what)")
            precondition(used <= limit, "1inch request budget exceeded")
        }
    }

    static func network() -> EVMNetworkState {
        EVMNetworkState(chain: .base, pendingNonces: [0, 0], baseFeePerGas: BigUInt(5_000_000),
                        priorityFees: EVMPriorityFees(slow: 1_000_000, normal: 1_000_000, fast: 1_000_000),
                        gasEstimate: 46_000, l1DataFee: nil, nativeBalance: 0, destinationHasCode: true)
    }

    static func sign(_ plan: OneInchLimitOrderPlan, key: SecureBytes) throws -> SignedTransaction {
        let message = try #require(plan.signingPlan.transactions.last as? EIP712ValidatedMessage)
        #expect(message.digest == plan.orderHash)
        let (compact, recoveryID) = try Secp256k1.signRecoverable(digest: message.digest, privateKey: key)
        return try message.assemble(with: [ProducedSignature(bytes: compact, recoveryID: recoveryID)])
    }

    /// Raw request outside the app's client, for diagnosis only: status and body text.
    static func raw(_ request: URLRequest, redacting key: String) async -> (Int, String) {
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: key, with: "<key>")
            return (status, text)
        } catch {
            return (-1, "transport error: \(error)")
        }
    }

    static func describe(_ label: String, _ plan: OneInchLimitOrderPlan, signature: SignedTransaction, owner: EVMAddress) throws {
        let body = try OneInchClient.submissionBody(plan, signature: signature, owner: owner)
        print("[1inch-live] \(label) body sent: \(String(decoding: body, as: UTF8.self))")
        print("[1inch-live] \(label) nonce=\(OneInchProtocol.nonce(ofTraits: plan.order.makerTraits)) expiration=\(OneInchProtocol.expiration(ofTraits: plan.order.makerTraits)) extensionBytes=\(plan.order.extensionData.count)")
    }

    @Test("Solo and CoW-sibling orders: the API accepts them, and the listed orders pass the wallet's checks")
    func orderbookRoundTrip() async throws {
        let key = try Self.apiKey()
        let client = OneInchClient(key: key)
        let base = Endpoints.oneInchOrderbook.baseURL
        let chainID = try #require(Chain.base.evmChainID)
        let budget = Budget()

        // A throwaway maker: fresh random key, no balance, no allowance, used only in this run.
        let secret = SecureBytes(capacity: 32)
        secret.replaceAll(with: try SecureRandom.bytes(32))
        defer { secret.wipe() }
        let account = try EVMAccount(path: DerivationPath("m/44'/60'/0'/0/0")!, publicKey: Secp256k1.publicKey(of: secret))
        let owner = account.address
        print("[1inch-live] maker \(owner.checksummed) (random, empty)")

        // Sell 1 USDC for WETH at 0.001 WETH per USDC, valid one hour (the CoW minimum).
        let intent = try CoWLimitOrderIntent(owner: owner, sell: .token(Self.usdc), buy: .token(Self.weth), sellAmount: Self.amount,
                                             price: try #require(CoWLimitPrice("0.001")), validFor: 3600)
        let tokenState = EVMTokenState(contractHasCode: true, balance: Self.amount, allowance: Self.amount)
        let now = Date()

        // (1) Solo, through the production planner. Allowance equal to the amount: the plan is just the message.
        let soloState = OneInchChainState(network: Self.network(), allowance: Self.amount, slot: try OneInchNonces.randomSlot(),
                                          slotWord: 0, openSellTotal: 0)
        let solo = try DualLimitPlanner.planSolo(walletID: UUID(), account: account, intent: intent, state: soloState,
                                                 sellTokenState: tokenState, now: now)
        #expect(solo.signingPlan.transactions.count == 1 && solo.cowUID == nil)
        let soloSignature = try Self.sign(solo, key: secret)

        // (2) Dual: the CoW order as CoWPlanner builds it (never sent), and the 1inch sibling with the predicate.
        let cowState = CoWChainState(network: Self.network(), sellToken: tokenState)
        let dualState = OneInchChainState(network: Self.network(), allowance: Self.amount, slot: try OneInchNonces.randomSlot(),
                                          slotWord: 0, openSellTotal: 0)
        let dual = try DualLimitPlanner.plan(walletID: UUID(), account: account, intent: intent, cowState: cowState,
                                             oneInchState: dualState, now: now)
        let sibling = dual.oneInch
        #expect(sibling.signingPlan.transactions.count == 1 && sibling.cowUID == dual.cow.uid)
        try sibling.order.check(owner: owner, cowUID: dual.cow.uid)
        let siblingSignature = try Self.sign(sibling, key: secret)
        print("[1inch-live] CoW uid (not sent) \(Hex.encode(dual.cow.uid, prefix: true))")

        try Self.describe("solo", solo, signature: soloSignature, owner: owner)
        try Self.describe("sibling", sibling, signature: siblingSignature, owner: owner)

        // Submit each with the app's client. On a refusal, replay the same body once to read the reason.
        var accepted = [String: Bool]()
        for (label, plan, signature) in [("solo", solo, soloSignature), ("sibling", sibling, siblingSignature)] {
            budget.spend("POST /\(chainID) \(label)")
            do {
                try await client.submit(plan, signature: signature, owner: owner)
                accepted[label] = true
                print("[1inch-live] \(label) submit: accepted (2xx) hash \(Hex.encode(plan.orderHash, prefix: true))")
            } catch {
                accepted[label] = false
                print("[1inch-live] \(label) submit: client error \(error)")
                if case OneInchClientError.rejected = error {
                    var request = URLRequest(url: base.appendingPathComponent("\(chainID)"), timeoutInterval: 15)
                    request.httpMethod = "POST"
                    request.httpBody = try OneInchClient.submissionBody(plan, signature: signature, owner: owner)
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.setValue("application/json", forHTTPHeaderField: "Accept")
                    request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                    budget.spend("POST /\(chainID) \(label) replay for the error text")
                    let (status, text) = await Self.raw(request, redacting: key)
                    print("[1inch-live] \(label) replay: HTTP \(status) \(text)")
                }
            }
        }
        #expect(accepted["solo"] == true)
        #expect(accepted["sibling"] == true)

        if accepted.values.contains(true) {
            try await Task.sleep(nanoseconds: 3_000_000_000)

            // Each accepted order by hash, through the client (with its verification).
            for (label, plan) in [("solo", solo), ("sibling", sibling)] where accepted[label] == true {
                budget.spend("GET order \(label)")
                do {
                    let listed = try await client.order(hash: plan.orderHash, owner: owner, chain: .base)
                    print("[1inch-live] \(label) order(hash:): \(listed.map { "verified kind=\($0.kind) remaining=\($0.remainingMakerAmount?.decimalString ?? "nil")" } ?? "nil (unknown or failed verification)")")
                    #expect(listed?.orderHash == plan.orderHash)
                    if label == "solo" { #expect(listed?.kind == .solo) } else { #expect(listed?.kind == .sibling(cowUID: dual.cow.uid)) }
                    #expect(listed?.order == plan.order)
                } catch {
                    print("[1inch-live] \(label) order(hash:): error \(error)")
                    Issue.record("order(hash:) \(label): \(error)")
                }
            }

            // The owner's list, through the client.
            budget.spend("GET address list (client)")
            do {
                let list = try await client.orders(owner: owner, chain: .base, statuses: "1,2,3")
                print("[1inch-live] orders(1,2,3): \(list.orders.count) verified, \(list.unrecognized) unrecognized")
                for item in list.orders { print("[1inch-live]   listed \(Hex.encode(item.orderHash, prefix: true)) kind=\(item.kind)") }
                if accepted["solo"] == true { #expect(list.orders.contains { $0.orderHash == solo.orderHash && $0.kind == .solo }) }
                if accepted["sibling"] == true {
                    #expect(list.orders.contains { $0.orderHash == sibling.orderHash && $0.kind == .sibling(cowUID: dual.cow.uid) })
                }
                #expect(list.unrecognized == 0)
            } catch {
                print("[1inch-live] orders(1,2,3): error \(error)")
                Issue.record("orders(statuses:): \(error)")
            }

            // The same list raw, to see the fields the app ignores (status, orderInvalidReason, makerBalance...).
            var components = URLComponents(url: base.appendingPathComponent("\(chainID)/address/\(TradeWire.lower(owner))"), resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "statuses", value: "1,2,3"), URLQueryItem(name: "limit", value: "100")]
            var request = URLRequest(url: components.url!, timeoutInterval: 15)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            budget.spend("GET address list (raw)")
            let (status, text) = await Self.raw(request, redacting: key)
            print("[1inch-live] raw list: HTTP \(status) \(text)")
        }

        // What the API says about fees for this pair (does the public orderbook require the FeeTaker extension?).
        var fee = URLComponents(url: base.appendingPathComponent("\(chainID)/fee-info"), resolvingAgainstBaseURL: false)!
        fee.queryItems = [
            URLQueryItem(name: "makerAsset", value: TradeWire.lower(Self.usdc.contract)),
            URLQueryItem(name: "takerAsset", value: TradeWire.lower(Self.weth.contract)),
            URLQueryItem(name: "makerAmount", value: solo.order.makingAmount.decimalString),
            URLQueryItem(name: "takerAmount", value: solo.order.takingAmount.decimalString),
        ]
        var feeRequest = URLRequest(url: fee.url!, timeoutInterval: 15)
        feeRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        feeRequest.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        budget.spend("GET fee-info")
        let (feeStatus, feeText) = await Self.raw(feeRequest, redacting: key)
        print("[1inch-live] fee-info: HTTP \(feeStatus) \(feeText)")
        print("[1inch-live] requests used: \(budget.used)/\(budget.limit)")
    }
}
