import Foundation
import Testing
@testable import EscaliburEngines
@testable import EscaliburNetwork
import EscaliburChains
import EscaliburCore

/// A caca de bugs da ponte de 19/12/2026, no motor: o valor abaixo do minimo do Across e a prova de que um deposito nao saiu.
@Suite("Ponte: motor, correcoes de 19/12/2026")
struct BridgeEngineFixes1219Tests {
    static let owner = try! EVMAddress("0x9d8A62f656a8d1615C1294fd71e9CFb3E4855A4F")
    static let quotedAt = Date(timeIntervalSince1970: 1_791_769_979)

    struct NoChain: BridgeChainReading {
        func readMesh(intent: BridgeIntent, minimum: BigUInt?) async throws -> MeshQuote { throw BridgeRefusal.simulationUnavailable }
        func readBridge(for quote: ValidatedBridgeQuote, localNextNonce: UInt64?) async throws -> BridgeChainState { throw BridgeRefusal.simulationUnavailable }
    }

    static func engine(now: Date) -> BridgeEngine {
        BridgeEngine(iris: CircleIrisClient(), across: AcrossClient(), state: NoChain(), reader: .shared, market: .shared, now: { now })
    }

    static func acrossRecord() throws -> BridgeRecord {
        let intent = try BridgeIntent(owner: owner, asset: .eth, from: .base, to: .optimism, amount: BigUInt.power(of: 10, 17))
        let stamp = UInt32(quotedAt.timeIntervalSince1970)
        let quote = AcrossQuote(
            inputAmount: intent.amount, outputAmount: intent.amount - BigUInt.power(of: 10, 14), quoteTimestamp: stamp, fillDeadline: stamp + 7_200,
            exclusiveRelayer: nil, exclusivityDeadline: 0, estimatedFillSeconds: 300, maxDeposit: BigUInt.power(of: 10, 24),
            maxDepositInstant: BigUInt.power(of: 10, 24), minDeposit: 1, spokePool: intent.from.across!.spokePool,
            destinationSpokePool: intent.to.across!.spokePool
        )
        let validated = try BridgeValidator.across(intent, quote: quote, usdPrice: TradeDecimal("3000"), now: quotedAt)
        return BridgeRecord(quote: validated, walletID: UUID(), depositTxHash: "0x" + String(repeating: "ab", count: 32), now: quotedAt)
    }

    @Test("Abaixo do minimo do Across: \"valor abaixo do minimo\", com o minimo em USDC quando a API diz qual, nunca \"tente de novo\"")
    func amountTooLow() {
        let low = BridgeEngineMessages.userFacing(AcrossClientError.amountTooLow, .quote, chain: .base, units: (6, "USDC"))
        #expect(low.errorDescription == "Valor abaixo do mínimo desta rota. Aumente o valor.")
        let minimum = BridgeEngineMessages.userFacing(BridgeRefusal.belowMinimum(minimum: BigUInt(500_329)), .quote, chain: .base, units: (6, "USDC"))
        let shown = EVMEngineText.amount(BigUInt(500_329), decimals: 6, symbol: "USDC")
        #expect(shown.contains("500329") && shown.hasSuffix("USDC"))
        #expect(minimum.errorDescription == "Valor abaixo do mínimo desta rota agora: \(shown). Aumente o valor.")
        #expect(minimum.errorDescription?.contains("menor unidade") == false)
        let plain = BridgeEngineMessages.userFacing(BridgeRefusal.belowMinimum(minimum: 1), .quote, chain: .base)
        #expect(plain.errorDescription == "Valor abaixo do mínimo desta rota. Aumente o valor.")
    }

    @Test("O 400 AMOUNT_TOO_LOW do Across vira amountTooLow; outra recusa segue pelo status")
    func acrossRefusal() {
        let body = Data(#"{"type":"AcrossApiError","code":"AMOUNT_TOO_LOW","status":400,"message":"Sent amount is too low relative to fees"}"#.utf8)
        #expect((AcrossClient.refusal(HTTPClient.Refusal(status: 400, body: body)) as? AcrossClientError) == .amountTooLow)
        #expect((AcrossClient.refusal(HTTPClient.Refusal(status: 400, body: Data("{}".utf8))) as? HTTPClient.Failure) == .status(400))
        #expect((AcrossClient.refusal(HTTPClient.Refusal(status: 429, body: body)) as? HTTPClient.Failure) == .status(429))
    }

    @Test("Across: o deposito que a rede nao conhece so e \"nao saiu\" uma hora depois do prazo do SpokePool, e so ate um dia do envio")
    func acrossNeverLeft() async throws {
        let record = try Self.acrossRecord()
        let from = try #require(record.from)
        let deadline = Date(timeIntervalSince1970: TimeInterval(try #require(record.fillDeadline)))
        // Antes do prazo e da margem: pode entrar ainda (e sem o nonce do deposito, nao ha outra prova).
        #expect(await !Self.engine(now: deadline).depositNeverLeft(record, from: from, owner: Self.owner))
        #expect(await !Self.engine(now: deadline.addingTimeInterval(3_500)).depositNeverLeft(record, from: from, owner: Self.owner))
        // Uma hora depois do prazo: o SpokePool recusaria o deposito, nada sai.
        #expect(await Self.engine(now: deadline.addingTimeInterval(3_700)).depositNeverLeft(record, from: from, owner: Self.owner))
        // Passado um dia do envio, a ausencia do hash nao prova mais nada (o indice dos nos).
        #expect(await !Self.engine(now: Self.quotedAt.addingTimeInterval(25 * 3_600)).depositNeverLeft(record, from: from, owner: Self.owner))
    }

    struct NonceChain: BridgeChainReading {
        let used: Bool
        func readMesh(intent: BridgeIntent, minimum: BigUInt?) async throws -> MeshQuote { throw BridgeRefusal.simulationUnavailable }
        func readBridge(for quote: ValidatedBridgeQuote, localNextNonce: UInt64?) async throws -> BridgeChainState { throw BridgeRefusal.simulationUnavailable }
        func cctpNonceUsed(chain: Chain, nonce: [UInt8]) async throws -> Bool { used }
    }

    /// Uma mensagem real do CCTP V2 (a da `CCTPMessageTests`): aqui so contam o nonce e o valor cunhado.
    static let message = try! CCTPMessage([UInt8](hex: "00000001000000060000001a5276d28d862f54a9d06b57bd4398b78bd647c015dc0876b3284e05a2fd3e551e00000000000000000000000028b5a0e9c621a5badaa536219b3a228c8168cf5d00000000000000000000000028b5a0e9c621a5badaa536219b3a228c8168cf5d0000000000000000000000000000000000000000000000000000000000000000000003e8000007d000000001000000000000000000000000833589fcd6edb6e08f4c7c32d4f71b54bda02913000000000000000000000000f5ed4f07cddd8cf29e33ee3b7a0266d5538de91200000000000000000000000000000000000000000000000000000000000052ac000000000000000000000000b3fa262d0fb521cc93be83d87b322b8a23daf3f00000000000000000000000000000000000000000000000000000000000003d940000000000000000000000000000000000000000000000000000000000003d940000000000000000000000000000000000000000000000000000000000000000636374702d666f72776172640000000000000000000000000000000000000000")!)

    @Test("Entrega da Circle falha: o nonce ja usado no destino e chegada (sem hash); livre, o resgate")
    func claimProgressByNonce() async throws {
        let intent = try BridgeIntent(owner: Self.owner, asset: .usdc, from: .base, to: .arbitrum, amount: 100_000_000)
        let fees = CCTPFees(fast: nil, standard: .init(protocolBps: TradeDecimal("0")!, forwardFee: BigUInt(54_386)))
        let quote = try BridgeValidator.cctp(intent, route: .cctpStandard, fees: fees, fastAllowance: nil, now: Self.quotedAt)
        let record = BridgeRecord(quote: quote, walletID: UUID(), depositTxHash: "0x" + String(repeating: "ab", count: 32), now: Self.quotedAt)
        let to = try #require(record.to)
        func engine(_ used: Bool) -> BridgeEngine {
            BridgeEngine(iris: CircleIrisClient(), across: AcrossClient(), state: NonceChain(used: used), reader: .shared, market: .shared,
                         now: { Self.quotedAt })
        }
        let minted = try await engine(true).claimProgress(record, to: to, owner: Self.owner, message: Self.message)
        #expect(minted == .arrived(txHash: "", amount: Self.message.mintedAmount))
        #expect(try await engine(false).claimProgress(record, to: to, owner: Self.owner, message: Self.message) == .needsClaim)
        // Sem leitura do nonce (o leitor de teste recusa), nada e dado como chegado nem como resgate: o erro sobe.
        await #expect(throws: BridgeRefusal.self) {
            _ = try await BridgeEngine(iris: CircleIrisClient(), across: AcrossClient(), state: NoChain(), reader: .shared, market: .shared,
                                       now: { Self.quotedAt }).claimProgress(record, to: to, owner: Self.owner, message: Self.message)
        }
        #expect(BridgeEngine.claimGrace == 30 * 60)
    }

    @Test("CCTP sem o nonce do deposito: nunca \"nao saiu\" por tempo, a queima assinada vale para sempre")
    func cctpNeverByTime() async throws {
        let intent = try BridgeIntent(owner: Self.owner, asset: .usdc, from: .base, to: .arbitrum, amount: 100_000_000)
        let fees = CCTPFees(fast: nil, standard: .init(protocolBps: TradeDecimal("0")!, forwardFee: BigUInt(54_386)))
        let quote = try BridgeValidator.cctp(intent, route: .cctpStandard, fees: fees, fastAllowance: nil, now: Self.quotedAt)
        let record = BridgeRecord(quote: quote, walletID: UUID(), depositTxHash: "0x" + String(repeating: "ab", count: 32), now: Self.quotedAt)
        let from = try #require(record.from)
        for hours in [1.0, 5, 23] {
            #expect(await !Self.engine(now: Self.quotedAt.addingTimeInterval(hours * 3_600)).depositNeverLeft(record, from: from, owner: Self.owner))
        }
    }
}
