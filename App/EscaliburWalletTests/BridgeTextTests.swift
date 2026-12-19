import EscaliburChains
import EscaliburCore
import EscaliburEngines
import Foundation
import Testing
@testable import EscaliburWallet

/// O texto do andamento da ponte (caca de bugs de 19/12/2026): o deposito que nunca saiu, o resgate do CCTP, o prazo do
/// Across vencido e o tempo da padrao pela rede de origem.
struct BridgeTextTests {
    static let owner = try! EVMAddress("0x9d8A62f656a8d1615C1294fd71e9CFb3E4855A4F")
    static let now = Date(timeIntervalSince1970: 1_791_769_979)
    static let hash = "0x" + String(repeating: "ab", count: 32)

    static func cctp(from: Chain = .base, to: Chain = .arbitrum) throws -> BridgeRecord {
        let intent = try BridgeIntent(owner: owner, asset: .usdc, from: from, to: to, amount: 100_000_000)
        let fees = CCTPFees(fast: nil, standard: .init(protocolBps: TradeDecimal("0")!, forwardFee: BigUInt(54_386)))
        let quote = try BridgeValidator.cctp(intent, route: .cctpStandard, fees: fees, fastAllowance: nil, now: now)
        return BridgeRecord(quote: quote, walletID: UUID(), depositTxHash: hash, depositNonce: 4, now: now)
    }

    static func across(fill seconds: Int) throws -> BridgeRecord {
        let intent = try BridgeIntent(owner: owner, asset: .eth, from: .base, to: .optimism, amount: BigUInt.power(of: 10, 17))
        let stamp = UInt32(now.timeIntervalSince1970)
        let quote = AcrossQuote(
            inputAmount: intent.amount, outputAmount: intent.amount - BigUInt.power(of: 10, 14), quoteTimestamp: stamp, fillDeadline: stamp + 7_200,
            exclusiveRelayer: nil, exclusivityDeadline: 0, estimatedFillSeconds: seconds, maxDeposit: BigUInt.power(of: 10, 24),
            maxDepositInstant: BigUInt.power(of: 10, 24), minDeposit: 1, spokePool: intent.from.across!.spokePool,
            destinationSpokePool: intent.to.across!.spokePool
        )
        let validated = try BridgeValidator.across(intent, quote: quote, usdPrice: TradeDecimal("3000"), now: now)
        return BridgeRecord(quote: validated, walletID: UUID(), depositTxHash: hash, now: now)
    }

    @Test func neverLeft() throws {
        var record = try Self.cctp()
        let reading = BridgeText.status(record, .notSent)
        #expect(reading.title == "O depósito não saiu" && reading.done)
        #expect(reading.detail == "Este depósito não entrou na Base e não entra mais: o valor da ponte não saiu da conta.")
        record.state = .failed
        record.notSent = true
        #expect(BridgeText.status(record, nil).detail == reading.detail)
        #expect(record.removable)
        // O deposito que entrou e reverteu continua com o texto da taxa cobrada.
        record.notSent = nil
        #expect(BridgeText.status(record, nil).detail.contains("Só a taxa de rede foi cobrada"))
    }

    /// Auditoria de 19/12/2026, L8: com a autorizacao enviada antes do deposito, o texto diz que ela pode ter entrado.
    @Test func neverLeftWithApproval() throws {
        let base = try Self.cctp()
        let intent = try BridgeIntent(owner: Self.owner, asset: .usdc, from: .base, to: .arbitrum, amount: 100_000_000)
        let fees = CCTPFees(fast: nil, standard: .init(protocolBps: TradeDecimal("0")!, forwardFee: BigUInt(54_386)))
        let quote = try BridgeValidator.cctp(intent, route: .cctpStandard, fees: fees, fastAllowance: nil, now: Self.now)
        let record = BridgeRecord(quote: quote, walletID: base.walletID, depositTxHash: Self.hash, depositNonce: 4, approval: true, now: Self.now)
        #expect(record.approvalSent == true)
        #expect(BridgeText.status(record, .notSent).detail
                == "Este depósito não entrou na Base e não entra mais: o valor da ponte não saiu da conta. A autorização enviada antes dele pode ter entrado, com a taxa dela; ela vale só para este valor.")
    }

    /// Auditoria de 19/12/2026, M1 e L8: os estados que nao fecham sozinhos dizem o que a carteira nao sabe, e so eles pedem a
    /// confirmacao para parar de acompanhar.
    @Test func unprovenStates() throws {
        let record = try Self.cctp()
        let unknown = BridgeText.status(record, .depositUnknown)
        #expect(unknown.title == "Depósito sem confirmação" && !unknown.done)
        #expect(unknown.detail.contains("Atividade da Base"))
        let minted = BridgeText.status(record, .mintedUnverified)
        #expect(minted.title == "Cunhagem sem conferir" && !minted.done)
        #expect(minted.detail.hasSuffix("Confira o seu saldo de USDC na Arbitrum."))
        #expect(BridgeEngine.stopsWithConfirmation(.depositUnknown) && BridgeEngine.stopsWithConfirmation(.mintedUnverified))
        #expect(!BridgeEngine.stopsWithConfirmation(.depositPending) && !BridgeEngine.stopsWithConfirmation(.claiming)
                && !BridgeEngine.stopsWithConfirmation(nil))
    }

    /// Re-auditoria de 19/12/2026, N3: a ponte da Escalibur Cold com a entrega da Circle falha nao promete o resgate que a Cold
    /// ainda nao assina.
    @Test func coldClaimTextIsHonest() throws {
        let record = try Self.cctp()
        let cold = BridgeText.status(record, .needsClaim, cold: true)
        #expect(cold.title == "A entrega da Circle falhou" && !cold.done)
        #expect(cold.detail == "O USDC queimado só pode ser cunhado para a sua conta na Arbitrum. A Escalibur Cold ainda não assina o resgate nesta versão, e a carteira continua acompanhando esta ponte.")
        #expect(!cold.detail.contains("que você assina"))
        #expect(BridgeText.status(record, .needsClaim).detail.contains("que você assina e paga em ETH"))
        #expect(!BridgeClaimFlow.coldSignsClaim)
    }

    /// Re-auditoria de 19/12/2026, N2: a ponte parada nao e apagada; o texto diz como voltar, e no CCTP a confirmacao diz para
    /// nao parar sem o USDC na conta.
    @Test func stoppedBridge() throws {
        var record = try Self.cctp()
        record.stoppedAt = Self.now
        #expect(record.stopped && !record.tracked && !record.removable)
        let text = BridgeText.status(record, .mintedUnverified)
        #expect(text.title == "Acompanhamento parado" && text.done)
        #expect(text.detail.contains("Voltar a acompanhar"))
        #expect(BridgeText.stopCCTP.hasPrefix("Se o USDC ainda não chegou à sua conta, não pare"))
        #expect(BridgeText.stopCCTP.contains("Mostrar pontes paradas") && BridgeText.stopOther.contains("Voltar a acompanhar"))
        record.stoppedAt = nil
        #expect(record.tracked && BridgeText.status(record, .mintedUnverified).title == "Cunhagem sem conferir")
    }

    @Test func claim() throws {
        let record = try Self.cctp()
        let failed = BridgeText.status(record, .needsClaim)
        #expect(failed.title == "A entrega da Circle falhou" && !failed.done)
        #expect(failed.detail.contains("O resgate é uma transação na Arbitrum que você assina e paga em ETH"))
        #expect(!failed.detail.contains("a carteira resgata"))
        #expect(BridgeText.status(record, .claiming).title == "Resgatando na Arbitrum")
        #expect(!record.removable)
    }

    @Test func standardTimeBySource() throws {
        #expect(BridgeText.status(try Self.cctp(from: .linea, to: .base), .inFlight).detail
                == "A Circle espera a finalidade da Linea, de 6 a 32 horas, e entrega.")
        #expect(BridgeText.status(try Self.cctp(), .inFlight).detail == "A Circle espera a finalidade da Base, uns 15 a 19 minutos, e entrega.")
    }

    @Test func acrossExpiredAndEstimate() throws {
        let record = try Self.across(fill: 300)
        let expired = BridgeText.status(record, .refundPending)
        #expect(expired.title == "Prazo da entrega vencido" && !expired.done)
        #expect(expired.detail.contains("O Across devolve o depósito para a sua conta na Base"))
        #expect(BridgeText.status(record, .inFlight).detail == "Um relayer do Across entrega em uns 5 minutos.")
        #expect(BridgeText.status(try Self.across(fill: 20), .inFlight).detail == "Um relayer do Across entrega em segundos.")
    }
}
