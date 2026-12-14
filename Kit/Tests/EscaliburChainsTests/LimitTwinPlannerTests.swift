import Foundation
import Testing
@testable import EscaliburChains
import EscaliburCore

/// "Criar tambem na 1inch / na CoW" nos planejadores (pedido do dono, 14/12/2026): a gemea criada depois para uma ordem que ja
/// esta aberta num livro so sai com a mesma venda, o mesmo minimo e o MESMO prazo (o segundo exato), com a revisao das duas
/// (a linha do outro livro, o aceite e o pior caso, o dobro). Fora disso, nada e montado; e o caminho sem gemea nao muda.
@Suite("Gemea criada depois: planejadores", .oneInchOn)
struct LimitTwinPlannerTests {
    typealias S = TradeTestSupport
    typealias T = EVMTestSupport
    typealias D = DualLimitOrderTests

    static let wallet = UUID()
    /// Um segundo inteiro: o prazo exato e os limites conferidos sem fracao.
    static let now = D.now
    static var base: UInt32 { UInt32(now.timeIntervalSince1970) }
    static let day: UInt32 = 86_400

    static var account: EVMAccount { get throws { try T.account(T.testKey) } }

    /// Um UID da CoW com o dono e o prazo dados (o digesto nao importa ao planejador da 1inch).
    static func uid(validTo: UInt32, owner: EVMAddress = S.owner) -> [UInt8] {
        [UInt8](repeating: 0x5A, count: 32) + owner.bytes + withUnsafeBytes(of: validTo.bigEndian, Array.init)
    }

    /// A ordem limite USDC -> WETH na Base pelo minimo exato, com o prazo exato dado.
    static func intent(amount: BigUInt = 100_000_000, minimum: BigUInt = 40_000_000_000_000_000, sell: TradeAsset = .token(S.baseUSDC),
                       buy: TradeAsset = .token(D.baseWETH), validFor: TimeInterval = 3 * 86_400, exact: UInt32?) throws -> CoWLimitOrderIntent {
        var intent = try CoWLimitOrderIntent(owner: S.owner, sell: sell, buy: buy, sellAmount: amount, buyAmount: minimum, validFor: validFor,
                                             partiallyFillable: false)
        intent.exactValidTo = exact
        return intent
    }

    static func solo(_ intent: CoWLimitOrderIntent, twinOf uid: [UInt8]?, now: Date = now) throws -> OneInchLimitOrderPlan {
        try DualLimitPlanner.planSolo(walletID: Self.wallet, account: try Self.account, intent: intent, state: D.oneInchState(),
                                      sellTokenState: EVMTokenState(contractHasCode: true, balance: 500_000_000), twinOfCoW: uid, now: now)
    }

    // MARK: 1. A gemea na 1inch de uma ordem da CoW

    @Test("planSolo com twinOfCoW: o prazo do UID, o UID no plano, a linha da CoW, o aceite e o pior caso, o dobro")
    func soloTwinOfCoW() throws {
        // Um prazo que nao e o `validFor` contado de agora: a ordem sai com o do UID, segundo a segundo.
        let validTo = Self.base + 5 * Self.day + 17
        let uid = Self.uid(validTo: validTo)
        let intent = try Self.intent(exact: validTo)
        let plan = try Self.solo(intent, twinOf: uid)
        #expect(OneInchProtocol.expiration(ofTraits: plan.order.makerTraits) == UInt64(validTo))
        #expect(plan.cowUID == uid)
        try plan.order.checkSolo(owner: S.owner)
        #expect(plan.order.makingAmount == intent.sellAmount && plan.order.takingAmount == intent.buyAmount)
        // O UID nao vai na ordem assinada: so no plano (o registro).
        #expect(!Hex.encode(plan.order.extensionData).contains(Hex.encode(uid)))
        let review = plan.signingPlan.review
        #expect(review.lines.contains { $0.label == "Junto com a CoW" && $0.value == "A mesma venda está também na CoW, numa ordem separada. As duas podem executar." })
        #expect(review.lines.contains { $0.label == "Se uma executar" })
        #expect(review.lines.contains { $0.label == "Cancelar a outra" })
        let double = TradeText.amount(intent.sellAmount * BigUInt(2), intent.sell)
        #expect(review.acknowledgement != nil)
        #expect(review.acknowledgement == DualLimitPlanner.dualAcknowledgementText(double: double))
        #expect(review.acknowledgement?.contains("200") == true)
        #expect(review.outgoing?.amount == intent.sellAmount)
        #expect(review.worstCaseOutgoing?.amount == intent.sellAmount * BigUInt(2))
        #expect(review.worstCaseOutgoing?.assetID == review.outgoing?.assetID)
        #expect(review.voiceOutgoing?.amount == intent.sellAmount * BigUInt(2))
        // Nenhum texto com travessao.
        for line in review.lines { #expect(!line.value.contains("\u{2014}") && !line.label.contains("\u{2014}")) }
    }

    @Test("planSolo com twinOfCoW: os limites do prazo, 1 hora e 364 dias, contam o segundo exato")
    func soloTwinBounds() throws {
        let hour = UInt32(CoWProtocol.minValidity)
        let year = UInt32(CoWProtocol.untilCancelledValidity)
        for (validTo, accepted) in [(Self.base + hour, true), (Self.base + hour - 1, false), (Self.base + year, true), (Self.base + year + 1, false)] {
            let uid = Self.uid(validTo: validTo)
            if accepted {
                let plan = try Self.solo(try Self.intent(exact: validTo), twinOf: uid)
                #expect(OneInchProtocol.expiration(ofTraits: plan.order.makerTraits) == UInt64(validTo))
            } else {
                #expect(throws: DualLimitRefusal.cow(.validityOutOfRange), "\(validTo - Self.base)") {
                    try Self.solo(try Self.intent(exact: validTo), twinOf: uid)
                }
            }
        }
    }

    // MARK: 2. As recusas

    @Test("planSolo com twinOfCoW recusa: UID de outro dono, prazo diferente do UID, sem prazo exato, menos de 1 hora, mais de 364 dias, rede sem as duas")
    func soloTwinRefusals() throws {
        let validTo = Self.base + 2 * Self.day
        let refusal = DualLimitRefusal.cow(.validityOutOfRange)
        // UID de outro dono.
        #expect(throws: refusal) { try Self.solo(try Self.intent(exact: validTo), twinOf: Self.uid(validTo: validTo, owner: T.address("0xF977814e90dA44bFA03b6295A0616a897441aceC"))) }
        // O prazo exato diferente do UID, para mais e para menos.
        #expect(throws: refusal) { try Self.solo(try Self.intent(exact: validTo + 1), twinOf: Self.uid(validTo: validTo)) }
        #expect(throws: refusal) { try Self.solo(try Self.intent(exact: validTo - 1), twinOf: Self.uid(validTo: validTo)) }
        // Sem o prazo exato: o UID sozinho nao basta.
        #expect(throws: refusal) { try Self.solo(try Self.intent(exact: nil), twinOf: Self.uid(validTo: validTo)) }
        // Menos de 1 hora e alem do "ate cancelar".
        let soon = Self.base + 1_800
        #expect(throws: refusal) { try Self.solo(try Self.intent(exact: soon), twinOf: Self.uid(validTo: soon)) }
        let far = Self.base + UInt32(CoWProtocol.untilCancelledValidity) + 3_600
        #expect(throws: refusal) { try Self.solo(try Self.intent(exact: far), twinOf: Self.uid(validTo: far)) }
        // O UID com tamanho errado (o prazo nao se le): recusado.
        #expect(throws: refusal) { try Self.solo(try Self.intent(exact: validTo), twinOf: Array(Self.uid(validTo: validTo).dropFirst())) }
        // Rede sem as duas: a 1inch desligada (todas as redes da 1inch tem a CoW, entao o caminho e o interruptor).
        try OneInchProtocol.$enabledForTesting.withValue(false) {
            #expect(throws: DualLimitRefusal.unsupportedChain) { try Self.solo(try Self.intent(exact: validTo), twinOf: Self.uid(validTo: validTo)) }
        }
        // A Plasma: so a CoW.
        let plasma = try #require(Chain.all.first { $0.evmChainID == 9745 })
        #expect(!OneInchProtocol.supportsDual(plasma))
        let plasmaUSDT = EVMToken(chain: plasma, contract: T.address("0xB8CE59FC3717ada4C02eaDF9682A9e934F625ebb"), symbol: "USDT", decimals: 6)
        let plasmaUSDC = EVMToken(chain: plasma, contract: T.address("0x2d661C89D812261039AF9764eceaAee884f5F67F"), symbol: "USDC", decimals: 6)
        var onPlasma = try CoWLimitOrderIntent(owner: S.owner, sell: .token(plasmaUSDT), buy: .token(plasmaUSDC), sellAmount: 1_000_000,
                                               buyAmount: 990_000, validFor: 86_400)
        onPlasma.exactValidTo = validTo
        #expect(throws: DualLimitRefusal.unsupportedChain) { try Self.solo(onPlasma, twinOf: Self.uid(validTo: validTo)) }
    }

    // MARK: 3. O prazo exato so na gemea criada depois

    @Test("Sem gemea, planSolo recusa o prazo exato; as duas juntas (plan) tambem")
    func exactOnlyForTwin() throws {
        let validTo = Self.base + 2 * Self.day
        #expect(throws: DualLimitRefusal.cow(.validityOutOfRange)) { try Self.solo(try Self.intent(exact: validTo), twinOf: nil) }
        #expect(throws: DualLimitRefusal.cow(.validityOutOfRange)) {
            try DualLimitPlanner.plan(walletID: Self.wallet, account: try Self.account, intent: try Self.intent(exact: validTo),
                                      cowState: D.cowState(balance: 100_000_000), oneInchState: D.oneInchState(), now: Self.now)
        }
        // Sem o prazo exato, as duas e a so da 1inch saem como antes: o prazo conta de agora, e a revisao da so da 1inch nao
        // pede aceite nem fala da CoW.
        let solo = try Self.solo(try Self.intent(exact: nil), twinOf: nil)
        #expect(solo.cowUID == nil)
        #expect(OneInchProtocol.expiration(ofTraits: solo.order.makerTraits) == UInt64(Self.base) + 3 * 86_400)
        #expect(solo.signingPlan.review.acknowledgement == nil && solo.signingPlan.review.worstCaseOutgoing == nil)
        #expect(!solo.signingPlan.review.lines.contains { $0.label == "Junto com a CoW" || $0.label == "Se uma executar" })
        let both = try DualLimitPlanner.plan(walletID: Self.wallet, account: try Self.account, intent: try Self.intent(exact: nil),
                                             cowState: D.cowState(balance: 100_000_000), oneInchState: D.oneInchState(), now: Self.now)
        #expect(both.cow.order.validTo == Self.base + 3 * 86_400)
        #expect(OneInchProtocol.expiration(ofTraits: both.oneInch.order.makerTraits) == UInt64(both.cow.order.validTo))
    }

    // MARK: 4. A CoW com o prazo exato

    static func cowPlan(_ intent: CoWLimitOrderIntent, now: Date) throws -> CoWLimitOrderPlan {
        try CoWPlanner.planLimitOrder(walletID: Self.wallet, account: try Self.account, intent: intent, state: D.cowState(balance: 100_000_000),
                                      stackingConfirmed: true, now: now)
    }

    @Test("CoWPlanner com exactValidTo: o validTo e o exato, mesmo com agora fracionario, e o UID termina com ele")
    func cowExact() throws {
        let t = TimeInterval(Self.base)
        let fractional = Date(timeIntervalSince1970: t + 0.7)
        let exact = Self.base + 2 * Self.day + 33
        let plan = try Self.cowPlan(try Self.intent(exact: exact), now: fractional)
        #expect(plan.order.validTo == exact)
        #expect(Array(plan.uid.suffix(4)) == withUnsafeBytes(of: exact.bigEndian, Array.init))
        #expect(CoWProtocol.validTo(ofUID: plan.uid) == exact && CoWProtocol.owner(ofUID: plan.uid) == S.owner)
        let message = try #require(plan.signingPlan.transactions.last as? EIP712ValidatedMessage)
        guard case .number(let text)? = message.typedData.message["validTo"] else { Issue.record("validTo"); return }
        #expect(text == String(exact))
        // Com o prazo exato, a ordem nao e "ate cancelar", mesmo com o `validFor` de "ate cancelar".
        var untilCancelled = try Self.intent(validFor: CoWProtocol.untilCancelledValidity, exact: exact)
        #expect(!untilCancelled.isUntilCancelled)
        untilCancelled.exactValidTo = nil
        #expect(untilCancelled.isUntilCancelled)

        // Os limites, com agora fracionario: 1 hora e 364 dias contados do instante exato.
        let hour = UInt32(CoWProtocol.minValidity), year = UInt32(CoWProtocol.untilCancelledValidity)
        #expect(throws: CoWRefusal.validityOutOfRange) { try Self.cowPlan(try Self.intent(exact: Self.base + hour), now: fractional) }
        #expect(try Self.cowPlan(try Self.intent(exact: Self.base + hour + 1), now: fractional).order.validTo == Self.base + hour + 1)
        #expect(try Self.cowPlan(try Self.intent(exact: Self.base + year), now: fractional).order.validTo == Self.base + year)
        #expect(throws: CoWRefusal.validityOutOfRange) { try Self.cowPlan(try Self.intent(exact: Self.base + year + 1), now: fractional) }
        #expect(throws: CoWRefusal.validityOutOfRange) { try Self.cowPlan(try Self.intent(exact: Self.base - 10), now: fractional) }
        #expect(CoWLimitOrderIntent.acceptsExactValidTo(Self.base + hour, now: Self.now))
        #expect(!CoWLimitOrderIntent.acceptsExactValidTo(Self.base + hour, now: fractional))
        #expect(!CoWLimitOrderIntent.acceptsExactValidTo(Self.base + year + 1, now: Self.now))

        // So na ordem limite: a troca imediata com prazo exato e recusada.
        var instant = try CoWLimitOrderIntent(owner: S.owner, sell: .token(S.baseUSDC), buy: .token(D.baseWETH), sellAmount: 100_000_000,
                                              buyAmount: 1, validFor: CoWProtocol.instantValidity, style: .instant)
        instant.exactValidTo = exact
        #expect(throws: CoWRefusal.validityOutOfRange) { try Self.cowPlan(instant, now: fractional) }
    }

    @Test("CoWPlanner sem exactValidTo: o de antes, floor(agora + validFor)")
    func cowWithoutExactUnchanged() throws {
        let t = TimeInterval(Self.base)
        for fraction in [0.0, 0.3, 0.7, 0.999] {
            let plan = try Self.cowPlan(try Self.intent(validFor: 3 * 86_400, exact: nil), now: Date(timeIntervalSince1970: t + fraction))
            #expect(plan.order.validTo == Self.base + 3 * 86_400, "\(fraction)")
            #expect(CoWProtocol.validTo(ofUID: plan.uid) == plan.order.validTo)
        }
        // O "ate cancelar" de sempre.
        let until = try Self.cowPlan(try Self.intent(validFor: CoWProtocol.untilCancelledValidity, exact: nil), now: Date(timeIntervalSince1970: t + 0.7))
        #expect(until.order.validTo == Self.base + UInt32(CoWProtocol.untilCancelledValidity))
    }

    // MARK: 5. A regra da mensagem com o prazo exato

    static func order(validTo: UInt32) -> CoWOrder {
        CoWOrder(chain: .base, sellToken: S.baseUSDC.contract, buyToken: D.baseWETH.contract, receiver: S.owner, sellAmount: 100_000_000,
                 buyAmount: 40_000_000_000_000_000, validTo: validTo, appData: CoWAppData.limitOrder.hash, partiallyFillable: true)
    }

    static func validate(_ order: CoWOrder, rule: EIP712Rule) throws {
        _ = try EIP712ValidatedMessage(order.typedData(), chain: .base, account: try Self.account, allowlist: [rule])
    }

    @Test("orderRule com o prazo exato: so o segundo exato passa; um segundo antes ou depois, nao")
    func ruleNeedsTheExactSecond() throws {
        let exact = Self.base + 2 * Self.day + 33
        let rule = CoWPlanner.orderRule(chain: .base, order: Self.order(validTo: exact), now: Self.now, exactValidTo: exact)
        try Self.validate(Self.order(validTo: exact), rule: rule)
        #expect(throws: EIP712Error.notAllowlisted) { try Self.validate(Self.order(validTo: exact - 1), rule: rule) }
        #expect(throws: EIP712Error.notAllowlisted) { try Self.validate(Self.order(validTo: exact + 1), rule: rule) }
        // Um prazo que a janela de sempre aceitaria (7 dias de agora) tambem nao passa com o exato.
        #expect(throws: EIP712Error.notAllowlisted) { try Self.validate(Self.order(validTo: Self.base + 7 * Self.day), rule: rule) }
        // Sem o exato, a regra de sempre aceita o mesmo segundo a mais (dentro da janela de 1 hora a 30 dias).
        let plain = CoWPlanner.orderRule(chain: .base, order: Self.order(validTo: exact), now: Self.now)
        try Self.validate(Self.order(validTo: exact + 1), rule: plain)

        // O exato fora da janela (menos de 1 hora menos 60 s, ou alem do "ate cancelar" mais 60 s): nenhum prazo passa.
        let early = Self.base + UInt32(CoWProtocol.minValidity) - 61
        let earlyRule = CoWPlanner.orderRule(chain: .base, order: Self.order(validTo: early), now: Self.now, exactValidTo: early)
        #expect(throws: EIP712Error.notAllowlisted) { try Self.validate(Self.order(validTo: early), rule: earlyRule) }
        let late = Self.base + UInt32(CoWProtocol.untilCancelledValidity) + 61
        let lateRule = CoWPlanner.orderRule(chain: .base, order: Self.order(validTo: late), now: Self.now, exactValidTo: late)
        #expect(throws: EIP712Error.notAllowlisted) { try Self.validate(Self.order(validTo: late), rule: lateRule) }
        // Na borda da janela da regra (60 s de folga): passa.
        let edge = Self.base + UInt32(CoWProtocol.minValidity) - 60
        try Self.validate(Self.order(validTo: edge),
                          rule: CoWPlanner.orderRule(chain: .base, order: Self.order(validTo: edge), now: Self.now, exactValidTo: edge))
    }

    // MARK: 6. A gemea na CoW de uma ordem da 1inch

    /// Uma ordem so da 1inch como a que ja esta aberta: o prazo dela e o que a gemea na CoW tem de repetir.
    static func existing(validFor: TimeInterval = 4 * 86_400) throws -> OneInchOrder {
        try Self.solo(try Self.intent(validFor: validFor, exact: nil), twinOf: nil).order
    }

    static func cowTwin(_ intent: CoWLimitOrderIntent, oneInch: OneInchOrder, account: EVMAccount? = nil,
                        now: Date = now) throws -> CoWLimitOrderPlan {
        try DualLimitPlanner.planCoWTwin(walletID: Self.wallet, account: try account ?? Self.account, intent: intent,
                                         state: D.cowState(balance: 100_000_000), oneInch: oneInch, now: now)
    }

    @Test("planCoWTwin: a ordem da CoW com os tokens, os valores e o prazo da 1inch, a linha da 1inch, o aceite e o pior caso")
    func cowTwin() throws {
        let oneInch = try Self.existing()
        let exact = UInt32(OneInchProtocol.expiration(ofTraits: oneInch.makerTraits))
        #expect(exact == Self.base + 4 * Self.day)
        // O `validFor` do pedido nao conta: o prazo e o da 1inch.
        let intent = try Self.intent(validFor: 86_400, exact: exact)
        let plan = try Self.cowTwin(intent, oneInch: oneInch)
        #expect(plan.order.sellToken == oneInch.makerAsset && plan.order.buyToken == oneInch.takerAsset)
        #expect(plan.order.sellAmount == oneInch.makingAmount && plan.order.buyAmount == oneInch.takingAmount)
        #expect(plan.order.validTo == exact && plan.order.receiver == S.owner)
        #expect(CoWProtocol.validTo(ofUID: plan.uid) == exact)
        let review = plan.signingPlan.review
        #expect(review.lines.contains { $0.label == "Junto com a 1inch" && $0.value == "A mesma venda está também na 1inch, numa ordem separada. As duas podem executar." })
        #expect(review.lines.contains { $0.label == "Se uma executar" } && review.lines.contains { $0.label == "Cancelar a outra" })
        #expect(!review.lines.contains { $0.label == "Junto com a CoW" })
        #expect(review.acknowledgement == DualLimitPlanner.dualAcknowledgementText(double: TradeText.amount(intent.sellAmount * BigUInt(2), intent.sell)))
        #expect(review.outgoing?.amount == intent.sellAmount && review.worstCaseOutgoing?.amount == intent.sellAmount * BigUInt(2))
        #expect(review.kind == .limitOrder)

        // O plano devolvido e o novo (com a revisao da gemea), com as mesmas transacoes e a mesma ordem do plano da CoW de
        // sempre: a mensagem assinada e a mesma, o UID o mesmo.
        let direct = try Self.cowPlan(intent, now: Self.now)
        #expect(plan.uid == direct.uid && plan.order == direct.order && plan.appData == direct.appData)
        #expect(plan.signingPlan.id != direct.signingPlan.id)
        #expect(plan.signingPlan.transactions.count == direct.signingPlan.transactions.count)
        #expect((plan.signingPlan.transactions.last as? EIP712ValidatedMessage)?.digest == (direct.signingPlan.transactions.last as? EIP712ValidatedMessage)?.digest)
        #expect(plan.signingPlan.createdAt == direct.signingPlan.createdAt && plan.signingPlan.walletID == Self.wallet)
        #expect(plan.signingPlan.review.lines.count > direct.signingPlan.review.lines.count)
        #expect(direct.signingPlan.review.acknowledgement == nil)
        #expect(plan.orderSignatureIndex == plan.signingPlan.transactions.count - 1)
    }

    @Test("planCoWTwin recusa: valor, minimo, token ou prazo diferentes da 1inch, vender a nativa, comprar a nativa, sem prazo exato, ordem de outro dono")
    func cowTwinRefusals() throws {
        let oneInch = try Self.existing()
        let exact = UInt32(OneInchProtocol.expiration(ofTraits: oneInch.makerTraits))
        let mismatch = DualLimitRefusal.oneInch(.unexpectedTraits)
        // Valor e minimo.
        #expect(throws: mismatch) { try Self.cowTwin(try Self.intent(amount: 99_999_999, exact: exact), oneInch: oneInch) }
        #expect(throws: mismatch) { try Self.cowTwin(try Self.intent(minimum: 40_000_000_000_000_001, exact: exact), oneInch: oneInch) }
        #expect(throws: mismatch) { try Self.cowTwin(try Self.intent(minimum: 39_999_999_999_999_999, exact: exact), oneInch: oneInch) }
        // O token comprado.
        let other = EVMToken(chain: .base, contract: T.address("0x50c5725949A6F0c72E6C4a641F24049A917DB0Cb"), symbol: "DAI", decimals: 18)
        #expect(throws: mismatch) { try Self.cowTwin(try Self.intent(buy: .token(other), exact: exact), oneInch: oneInch) }
        // O prazo, um segundo para cada lado.
        #expect(throws: mismatch) { try Self.cowTwin(try Self.intent(exact: exact + 1), oneInch: oneInch) }
        #expect(throws: mismatch) { try Self.cowTwin(try Self.intent(exact: exact - 1), oneInch: oneInch) }
        // Vender ou comprar a nativa.
        #expect(throws: DualLimitRefusal.nativeBuyNotSupported) {
            try Self.cowTwin(try Self.intent(amount: 1_000_000_000_000_000, sell: .native(.base), exact: exact), oneInch: oneInch)
        }
        #expect(throws: DualLimitRefusal.nativeBuyNotSupported) { try Self.cowTwin(try Self.intent(buy: .native(.base), exact: exact), oneInch: oneInch) }
        // Sem o prazo exato.
        #expect(throws: DualLimitRefusal.cow(.validityOutOfRange)) { try Self.cowTwin(try Self.intent(exact: nil), oneInch: oneInch) }
        // A ordem da 1inch com menos de 1 hora: a CoW recusa o prazo.
        let soon = try Self.existing(validFor: 2 * 3_600)
        let soonExact = UInt32(OneInchProtocol.expiration(ofTraits: soon.makerTraits))
        #expect(throws: DualLimitRefusal.cow(.validityOutOfRange)) {
            try Self.cowTwin(try Self.intent(exact: soonExact), oneInch: soon, now: Self.now.addingTimeInterval(3_601))
        }
        // A ordem da 1inch de outro dono (a conta que assina nao e o maker): recusada pela conferencia da forma.
        let stranger = try T.account("0101010101010101010101010101010101010101010101010101010101010101")
        var foreign = try CoWLimitOrderIntent(owner: stranger.address, sell: .token(S.baseUSDC), buy: .token(D.baseWETH), sellAmount: 100_000_000,
                                              buyAmount: 40_000_000_000_000_000, validFor: 86_400)
        foreign.exactValidTo = exact
        #expect(throws: DualLimitRefusal.self) { try Self.cowTwin(foreign, oneInch: oneInch, account: stranger) }
        // Rede sem as duas.
        try OneInchProtocol.$enabledForTesting.withValue(false) {
            #expect(throws: DualLimitRefusal.unsupportedChain) { try Self.cowTwin(try Self.intent(exact: exact), oneInch: oneInch) }
        }
    }
}
