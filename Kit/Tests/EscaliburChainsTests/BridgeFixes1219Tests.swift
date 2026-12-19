import Foundation
import Testing
@testable import EscaliburChains
import EscaliburCore

/// A caca de bugs da ponte de 19/12/2026: o resgate do CCTP, o tempo da padrao por rede, a faixa da recotacao do CCTP e os
/// campos novos do registro.
@Suite("Ponte: correcoes de 19/12/2026")
struct BridgeFixes1219Tests {
    typealias B = BridgePlannerTests
    typealias S = TradeTestSupport
    typealias T = EVMTestSupport

    // MARK: Tempo da padrao por rede (#2)

    @Test("O tempo da transferencia padrao e o da tabela da Circle, pela rede de origem")
    func standardTime() throws {
        #expect(CCTPStandardTime.of(.linea) == .linea && CCTPStandardTime.linea.estimatedSeconds == 32 * 3_600)
        #expect(CCTPStandardTime.linea.text == "de 6 a 32 horas")
        for chain in [Chain.ethereum, .arbitrum, .base, .optimism, .unichain] {
            #expect(CCTPStandardTime.of(chain) == .ethereumFinality)
        }
        #expect(CCTPStandardTime.ethereumFinality.text == "uns 15 a 19 minutos")
        for chain in [Chain.polygon, .sonic, .plasma] { #expect(CCTPStandardTime.of(chain) == .seconds) }
        #expect(CCTPStandardTime.of(.bnb) == .unlisted && CCTPStandardTime.unlisted.text == "pode passar de uma hora")
        // Toda rede com CCTP da ponte esta na tabela.
        for chain in BridgeAllowlist.chains where chain.cctp != nil { #expect(CCTPStandardTime.of(chain.chain) != .unlisted) }

        let fromLinea = try B.usdcIntent(from: .linea, to: .base)
        let standard = try BridgeValidator.cctp(fromLinea, route: .cctpStandard, fees: B.fees, fastAllowance: nil, now: B.now)
        #expect(standard.estimatedSeconds == 32 * 3_600)
        let fromBase = try BridgeValidator.cctp(try B.usdcIntent(), route: .cctpStandard, fees: B.fees, fastAllowance: nil, now: B.now)
        #expect(fromBase.estimatedSeconds == 19 * 60)
        // A rapida da Linea custa 13 bps: passa do teto de 2 bps e nao entra (o teto nao sobe).
        let linea = CCTPFees(fast: .init(protocolBps: TradeDecimal("13")!, forwardFee: 54_386), standard: B.fees.standard)
        #expect(throws: BridgeRefusal.feeAboveCap) {
            try BridgeValidator.cctp(fromLinea, route: .cctpFast, fees: linea, fastAllowance: BigUInt(50_000_000_000_000), now: B.now)
        }
    }

    @Test("A revisao da padrao diz o tempo da rede de origem e nao promete resgate que nao existe")
    func reviewTexts() throws {
        let quote = try BridgeValidator.cctp(try B.usdcIntent(from: .linea, to: .base), route: .cctpStandard, fees: B.fees, fastAllowance: nil, now: B.now)
        let plan = try B.plan(quote, B.state(quote))
        let time = plan.review.lines.first { $0.label == "Tempo estimado" }?.value
        #expect(time == "Na Linea, de 6 a 32 horas: o tempo da finalidade de lá")
        let fallback = plan.review.lines.first { $0.label == "Se não chegar" }?.value ?? ""
        #expect(fallback.contains("a tela da ponte oferece o resgate") && !fallback.contains("a carteira resgata"))
        // Re-auditoria de 19/12/2026, N3: quem assina e a Escalibur Cold, que ainda nao assina o resgate. A revisao diz isso antes
        // do deposito, e nao promete o resgate.
        let cold = try BridgePlanner.planDeposit(walletID: B.wallet, account: try T.account(T.testKey), quote: quote, state: B.state(quote),
                                                 now: B.now, coldSigner: true)
        let coldFallback = cold.review.lines.first { $0.label == "Se não chegar" }?.value ?? ""
        #expect(coldFallback.contains("esta versão não faz o resgate pela Escalibur Cold") && !coldFallback.contains("a tela da ponte oferece o resgate"))
        #expect(coldFallback.hasPrefix("O USDC queimado só pode ser cunhado para a sua conta."))
        // O Across e a USDT0 nao tem resgate: a linha deles nao muda.
        let acrossIntent = try BridgeIntent(owner: B.owner, asset: .usdc, from: .base, to: .bnb, amount: BigUInt(100_000_000))
        let across = try BridgeValidator.across(acrossIntent, quote: B.acrossQuote(acrossIntent, output: BigUInt(decimal: "99800000000000000000")!),
                                                usdPrice: nil, now: B.now)
        let hot = try B.plan(across, B.state(across)).review.lines.first { $0.label == "Se não chegar" }?.value
        let acrossCold = try BridgePlanner.planDeposit(walletID: B.wallet, account: try T.account(T.testKey), quote: across, state: B.state(across),
                                                       now: B.now, coldSigner: true).review.lines.first { $0.label == "Se não chegar" }?.value
        #expect(hot != nil && hot == acrossCold)
    }

    // MARK: Recotacao do CCTP (#6)

    @Test("CCTP: a taxa da Circle que sobe um fio vale, com o minimo novo em destaque; acima da faixa, recusa")
    func cctpRequote() throws {
        let fresh = try B.cctpQuote(.cctpStandard)
        let fee = fresh.intent.amount - fresh.minimumReceived
        // Ate 25% da taxa mostrada a menos: a cotacao nova, com o mostrado guardado.
        let shown = fresh.minimumReceived + fee / 4
        guard case .lower(let kept, let from) = BridgeRequote.settle(fresh, shownMinimum: shown) else { Issue.record("faixa"); return }
        #expect(kept == fresh && from == shown)
        #expect(BridgeRequote.settle(fresh, shownMinimum: shown).loweredNotice != nil)
        // Um wei a mais que a faixa: recusa.
        let outside = fresh.minimumReceived + fee / 4 + 1
        let shownFee = fresh.intent.amount - outside
        let drop = outside - fresh.minimumReceived
        let within = drop * 100 <= shownFee * 25 || drop * 10_000 <= outside * 5
        if within {
            guard case .lower = BridgeRequote.settle(fresh, shownMinimum: outside) else { Issue.record("limite"); return }
        } else {
            guard case .changed = BridgeRequote.settle(fresh, shownMinimum: outside) else { Issue.record("fora"); return }
        }
        // Bem acima: recusa sempre.
        guard case .changed = BridgeRequote.settle(fresh, shownMinimum: fresh.intent.amount) else { Issue.record("muito"); return }
        // Melhor ou igual: vale a nova, sem destaque.
        guard case .same = BridgeRequote.settle(fresh, shownMinimum: fresh.minimumReceived) else { Issue.record("igual"); return }
    }

    // MARK: Registro (#3, #7, #8)

    @Test("O registro antigo, sem os campos novos, ainda abre; os novos vao e voltam")
    func recordCodable() throws {
        let quote = try B.cctpQuote(.cctpStandard)
        var record = BridgeRecord(quote: quote, walletID: B.wallet, depositTxHash: "0x" + String(repeating: "ab", count: 32), depositNonce: 9, now: B.now)
        #expect(record.depositNonce == 9 && record.estimatedSeconds == quote.estimatedSeconds && !record.removable)
        record.claimTxHash = "0x" + String(repeating: "cd", count: 32)
        record.claimedAt = B.now
        record.stoppedAt = B.now
        #expect(record.stopped && !record.tracked)
        let data = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(BridgeRecord.self, from: data) == record)

        var old = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        for key in ["depositNonce", "estimatedSeconds", "notSent", "claimTxHash", "claimedAt", "approvalSent", "stoppedAt"] { old[key] = nil }
        let decoded = try JSONDecoder().decode(BridgeRecord.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(decoded.depositNonce == nil && decoded.claimTxHash == nil && decoded.notSent == nil && decoded.state == .pending)
        // N2 (re-auditoria de 19/12/2026): o registro antigo, sem `stoppedAt`, segue acompanhado.
        #expect(decoded.stoppedAt == nil && decoded.approvalSent == nil && decoded.tracked && !decoded.stopped)

        for state in [BridgeRecord.State.arrived, .refunded, .failed] {
            var done = record
            done.state = state
            #expect(done.removable)
        }
    }

    // MARK: Resgate do CCTP (#1)

    static let attestation = [UInt8](repeating: 7, count: 130)
    static let nonce = [UInt8](repeating: 0x42, count: 32)

    static func record() throws -> BridgeRecord {
        BridgeRecord(quote: try B.cctpQuote(.cctpStandard), walletID: B.wallet, depositTxHash: "0x" + String(repeating: "ab", count: 32), now: B.now)
    }

    /// A mensagem do CCTP V2 em `abi.encodePacked`, com os campos da queima e o que se quiser trocar.
    static func message(_ transfer: CCTPTransfer, feeExecuted: BigUInt? = nil, recipient: EVMAddress? = nil, amount: BigUInt? = nil,
                        destinationDomain: UInt32? = nil) -> [UInt8] {
        func u32(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.bigEndian, Array.init) }
        func u256(_ value: BigUInt) -> [UInt8] { value.bigEndianBytes(padTo: 32)! }
        let header = u32(1) + u32(transfer.sourceDomain) + u32(destinationDomain ?? transfer.destinationDomain) + nonce
            + CCTPMessage.word(BridgeAllowlist.tokenMessenger) + CCTPMessage.word(BridgeAllowlist.tokenMessenger)
            + [UInt8](repeating: 0, count: 32) + u32(2000) + u32(2000)
        let body = u32(1) + CCTPMessage.word(transfer.usdc) + CCTPMessage.word(recipient ?? transfer.recipient) + u256(amount ?? transfer.amount)
            + CCTPMessage.word(transfer.owner) + u256(transfer.maxFee) + u256(feeExecuted ?? transfer.maxFee) + u256(0)
            + CCTPCalldata.forwardHookData
        return header + body
    }

    static func messageReceivedLog(_ message: CCTPMessage) -> TradeSimulatedLog {
        let data = try! BridgeArrival.messageReceivedData.encodeCall([.uint(BigUInt(message.sourceDomain)), .fixedBytes(message.sender), .bytes([1, 2])])
        return TradeSimulatedLog(address: BridgeAllowlist.messageTransmitter,
                                 topics: [BridgeArrival.messageReceivedTopic, S.topic(S.owner), message.nonce, S.word(2000)],
                                 data: Array(data.dropFirst(4)))
    }

    static func simulation(_ message: CCTPMessage, source: String, minted: BigUInt? = nil, token: EVMAddress = BridgeAllowlist.arbitrum.usdc,
                           event: Bool = true, extra: [TradeSimulatedLog] = []) -> TradeSimulation {
        var logs = [S.transferLog(token, from: .zero, to: S.owner, minted ?? message.mintedAmount)] + extra
        if event { logs.append(messageReceivedLog(message)) }
        return TradeSimulation(source: source, calls: [TradeSimulatedCall(success: true, gasUsed: 150_000, logs: logs)])
    }

    static func claimState(_ message: CCTPMessage, implementation: EVMAddress? = nil, messenger: EVMAddress? = nil, used: Bool = false, code: Bool = false,
                           balance: BigUInt = BigUInt(decimal: "1000000000000000000")!, simulations: [TradeSimulation]? = nil) -> CCTPClaimState {
        CCTPClaimState(network: S.network(.arbitrum, balance: balance),
                       transmitterImplementation: implementation ?? BridgeAllowlist.arbitrum.cctp!.transmitterImplementation,
                       messengerImplementation: messenger ?? BridgeAllowlist.arbitrum.cctp!.messengerImplementation,
                       nonceUsed: used, ownerHasCode: code,
                       simulations: simulations ?? [simulation(message, source: "a"), simulation(message, source: "b")])
    }

    static func plan(_ record: BridgeRecord, _ bytes: [UInt8], _ state: CCTPClaimState, attestation: [UInt8] = Self.attestation) throws -> SigningPlan {
        try CCTPClaimPlanner.plan(walletID: B.wallet, account: try T.account(T.testKey), record: record, messageBytes: bytes,
                                  attestation: attestation, state: state, now: B.now)
    }

    @Test("O resgate e um receiveMessage desta mensagem, no MessageTransmitterV2 da lista, pela conta do dono, na rede de destino")
    func claimPlan() throws {
        let record = try Self.record()
        let transfer = try #require(record.cctpTransfer)
        let bytes = Self.message(transfer, feeExecuted: transfer.maxFee / 2)
        let message = try CCTPMessage(bytes)
        let plan = try Self.plan(record, bytes, Self.claimState(message))
        #expect(plan.chain == .arbitrum && plan.walletID == B.wallet && plan.transactions.count == 1)
        let transaction = try #require(plan.transactions.first as? EVMTransaction)
        #expect(transaction.to == BridgeAllowlist.messageTransmitter && transaction.value.isZero && transaction.nonce == 7)
        #expect(transaction.data == (try CCTPCalldata.encodeReceive(message: bytes, attestation: Self.attestation)))
        #expect(Array(transaction.data.prefix(4)) == CCTPCalldata.receiveMessage.selector)
        #expect(transaction.account.address == S.owner)
        // A revisao diz o que se assina: quanto chega, em que rede, a conta e a taxa.
        #expect(plan.review.title.hasPrefix("Resgatar ") && plan.review.title.hasSuffix(" na Arbitrum"))
        #expect(plan.review.incomingMinimum?.amount == message.mintedAmount && plan.review.outgoing == nil)
        #expect(plan.review.beneficiary == S.owner.checksummed)
        #expect(plan.review.lines.contains { $0.label == "Rede" && $0.value == "Arbitrum" })
        #expect(plan.review.lines.contains { $0.label == "Contrato da Circle" && $0.value == BridgeAllowlist.messageTransmitter.checksummed })
        #expect(plan.review.lines.contains { $0.label == "Taxa da rede (máxima)" })
        #expect(CCTPClaimPlanner.matches(plan, record: record, messageBytes: bytes, attestation: Self.attestation, walletID: B.wallet))
        #expect(!CCTPClaimPlanner.matches(plan, record: record, messageBytes: bytes, attestation: Self.attestation, walletID: UUID()))
        // A Iris que trocou a attestation depois do plano: o plano nao e mais o desta mensagem.
        #expect(!CCTPClaimPlanner.matches(plan, record: record, messageBytes: bytes, attestation: [UInt8](repeating: 8, count: 130), walletID: B.wallet))
    }

    @Test("O resgate recusa a mensagem de outra queima, o nonce ja usado, o contrato trocado, a conta com codigo e a falta de gas")
    func claimRefusals() throws {
        let record = try Self.record()
        let transfer = try #require(record.cctpTransfer)
        let bytes = Self.message(transfer)
        let message = try CCTPMessage(bytes)
        let stranger = S.stranger
        // Mensagem de outra pessoa, de outro valor, para outra rede: recusada antes de qualquer leitura.
        for other in [Self.message(transfer, recipient: stranger), Self.message(transfer, amount: transfer.amount + 1),
                      Self.message(transfer, destinationDomain: 2), Self.message(transfer, feeExecuted: transfer.maxFee + 1), Array(bytes.prefix(200))] {
            #expect(throws: BridgeRefusal.claimMismatch) { try Self.plan(record, other, Self.claimState(message)) }
        }
        // Attestation vazia ou cortada.
        #expect(throws: BridgeRefusal.claimMismatch) { try Self.plan(record, bytes, Self.claimState(message), attestation: []) }
        #expect(throws: BridgeRefusal.claimMismatch) { try Self.plan(record, bytes, Self.claimState(message), attestation: [1, 2, 3]) }
        // Ja cunhado: o nonce usado no destino.
        #expect(throws: BridgeRefusal.alreadyClaimed) { try Self.plan(record, bytes, Self.claimState(message, used: true)) }
        // O MessageTransmitterV2 com outro codigo.
        #expect(throws: BridgeRefusal.implementationChanged("MessageTransmitterV2 na Arbitrum")) {
            try Self.plan(record, bytes, Self.claimState(message, implementation: stranger))
        }
        // O TokenMessengerV2 do destino (quem cunha) com outro codigo (auditoria de 19/12/2026, informativo).
        #expect(throws: BridgeRefusal.implementationChanged("TokenMessengerV2 na Arbitrum")) {
            try Self.plan(record, bytes, Self.claimState(message, messenger: stranger))
        }
        #expect(throws: BridgeRefusal.destinationHasCode) { try Self.plan(record, bytes, Self.claimState(message, code: true)) }
        // Sem a moeda da rede de destino para o gas.
        #expect(throws: BridgeRefusal.self) { try Self.plan(record, bytes, Self.claimState(message, balance: 1)) }
        do {
            _ = try Self.plan(record, bytes, Self.claimState(message, balance: 1))
        } catch BridgeRefusal.plan(.insufficientNativeBalance) {
        } catch {
            Issue.record("esperava falta de gas: \(error)")
        }
        // Outra carteira (outra conta) nao assina o resgate desta ponte.
        #expect(throws: BridgeRefusal.ownerMismatch) {
            try CCTPClaimPlanner.plan(walletID: B.wallet, account: try T.account("0101010101010101010101010101010101010101010101010101010101010101"), record: record, messageBytes: bytes,
                                      attestation: Self.attestation, state: Self.claimState(message), now: B.now)
        }
    }

    @Test("A simulacao do resgate: duas fontes, o USDC do destino cunhado para o dono no valor da mensagem, o MessageReceived dela, nada saindo")
    func claimSimulation() throws {
        let record = try Self.record()
        let transfer = try #require(record.cctpTransfer)
        let bytes = Self.message(transfer)
        let message = try CCTPMessage(bytes)
        func refuses(_ simulations: [TradeSimulation]) {
            #expect(throws: BridgeRefusal.self) { try Self.plan(record, bytes, Self.claimState(message, simulations: simulations)) }
        }
        refuses([Self.simulation(message, source: "a")])
        refuses([Self.simulation(message, source: "a"), Self.simulation(message, source: "b", minted: message.mintedAmount - 1)])
        refuses([Self.simulation(message, source: "a"), Self.simulation(message, source: "b", token: S.stranger)])
        refuses([Self.simulation(message, source: "a"), Self.simulation(message, source: "b", event: false)])
        refuses([Self.simulation(message, source: "a"),
                 Self.simulation(message, source: "b", extra: [S.transferLog(BridgeAllowlist.arbitrum.usdc, from: S.owner, to: S.stranger, 1)])])
        refuses([Self.simulation(message, source: "a"),
                 Self.simulation(message, source: "b", extra: [S.approvalLog(BridgeAllowlist.arbitrum.usdc, owner: S.owner, spender: S.stranger, 1)])])
        refuses([Self.simulation(message, source: "a"),
                 TradeSimulation(source: "b", calls: [TradeSimulatedCall(success: false, gasUsed: 0, logs: [])])])
    }
}
