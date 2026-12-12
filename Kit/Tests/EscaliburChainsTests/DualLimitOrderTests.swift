import Foundation
import Testing
@testable import EscaliburChains
import EscaliburCore

/// Ordem limite nas duas (CoW + 1inch): duas ordens gemeas independentes, sem predicado, sem regra de saldo inteiro, cada
/// livro com a autorizacao exata da soma das ordens dele, e o cancelamento da CoW assinado junto (a quente).
@Suite("Troca: ordem limite dupla, CoW e 1inch", .oneInchOn)
struct DualLimitOrderTests {
    typealias S = TradeTestSupport
    typealias T = EVMTestSupport

    static let wallet = UUID()
    static let now = Date(timeIntervalSince1970: 1_790_400_000)
    static let baseWETH = EVMToken(chain: .base, contract: T.address("0x4200000000000000000000000000000000000006"), symbol: "WETH", decimals: 18)

    static func network(_ chain: Chain = .base, native: BigUInt = BigUInt(decimal: "2000000000000000000")!) -> EVMNetworkState {
        EVMNetworkState(chain: chain, pendingNonces: [3, 3], baseFeePerGas: BigUInt(5_000_000),
                        priorityFees: EVMPriorityFees(slow: 1_000_000, normal: 1_000_000, fast: 1_000_000),
                        gasEstimate: 46_000, l1DataFee: BigUInt(1_000_000_000), nativeBalance: native, destinationHasCode: true)
    }

    static func cowState(balance: BigUInt, open: BigUInt = 0, native: BigUInt = BigUInt(decimal: "2000000000000000000")!) -> CoWChainState {
        CoWChainState(network: network(native: native), sellToken: EVMTokenState(contractHasCode: true, balance: balance, allowance: 0),
                      openOrdersSellTotal: open)
    }

    /// Os termos do /fee-info da Base em 29/11/2026: 30 bps, sem desconto, um endereco na whitelist.
    static let fee = try! OneInchFeeTerms(feeBps: 30, whitelistDiscountPercent: 0,
                                          whitelist: [T.address("0x9c4dffb4f7e8217a8ac0555d67e125f8769284ba")])

    static func oneInchState(allowance: BigUInt = 0, slot: UInt64 = 7, word: BigUInt = 0, open: BigUInt = 0) -> OneInchChainState {
        OneInchChainState(network: network(), allowance: allowance, slot: slot, slotWord: word, openSellTotal: open, fee: fee)
    }

    static func intent(amount: BigUInt = 100_000_000, buy: TradeAsset = .token(baseWETH)) throws -> CoWLimitOrderIntent {
        try CoWLimitOrderIntent(owner: S.owner, sell: .token(S.baseUSDC), buy: buy, sellAmount: amount,
                                price: CoWLimitPrice("0.0004")!, validFor: 3 * 24 * 3600)
    }

    static func plan(balance: BigUInt = 100_000_000, cowOpen: BigUInt = 0, oneInchOpen: BigUInt = 0, cowAllowance: BigUInt = 0,
                     oneInchAllowance: BigUInt = 0, amount: BigUInt = 100_000_000, slot: UInt64 = 7) throws -> DualLimitOrderPlan {
        let cow = CoWChainState(network: network(), sellToken: EVMTokenState(contractHasCode: true, balance: balance, allowance: cowAllowance),
                                openOrdersSellTotal: cowOpen)
        return try DualLimitPlanner.plan(walletID: Self.wallet, account: try T.account(T.testKey), intent: try Self.intent(amount: amount),
                                         cowState: cow, oneInchState: Self.oneInchState(allowance: oneInchAllowance, slot: slot, open: oneInchOpen),
                                         now: Self.now)
    }

    @Test("Gemeas sem predicado: a da 1inch e a ordem so dela, com a mesma venda e o mesmo prazo; nenhum cancelamento no plano")
    func plansBoth() throws {
        let plan = try Self.plan()
        let cowTx = plan.cow.signingPlan.transactions
        let oneTx = plan.oneInch.signingPlan.transactions
        #expect(cowTx.count == 2 && oneTx.count == 2)
        let cowApprove = cowTx[0] as! EVMTransaction
        let oneApprove = oneTx[0] as! EVMTransaction
        #expect(cowApprove.nonce == 3 && oneApprove.nonce == 4)
        #expect(oneApprove.to == S.baseUSDC.contract)
        #expect(oneApprove.data == ERC20.approve(spender: OneInchProtocol.router, amount: 100_000_000))
        let order = plan.oneInch.order
        // Nenhum predicado: a extensao e a FeeTaker so, a mesma da ordem so da 1inch, e passa na conferencia dela.
        let fields = try #require(OneInchProtocol.decodeExtension(order.extensionData))
        #expect(fields[4].isEmpty)
        try order.checkSolo(owner: S.owner)
        #expect(order.extensionData == (try OneInchProtocol.feeExtension(chain: .base, receiver: S.owner, terms: Self.fee)))
        let seed = OneInchOrder.soloSeed(owner: S.owner, sellToken: order.makerAsset, buyToken: order.takerAsset, making: order.makingAmount,
                                         taking: order.takingAmount, traits: order.makerTraits)
        #expect(order.salt == OneInchProtocol.salt(extension: order.extensionData, seed: seed))
        // A compra vai a FeeTaker, que a repassa ao dono gravado na extensao.
        #expect(order.maker == S.owner && order.receiver == OneInchProtocol.feeTaker && order.payee == S.owner)
        #expect(order.fee == Self.fee)
        #expect(order.makingAmount == plan.cow.order.sellAmount && order.takingAmount == plan.cow.order.buyAmount)
        #expect(order.makerAsset == plan.cow.order.sellToken && order.takerAsset == plan.cow.order.buyToken)
        #expect(OneInchProtocol.expiration(ofTraits: order.makerTraits) == UInt64(plan.cow.order.validTo))
        #expect(OneInchProtocol.nonce(ofTraits: order.makerTraits) == OneInchNonces.nonce(slot: 7))
        // O laco fica so no registro: o plano guarda o UID, a ordem assinada nao.
        #expect(plan.oneInch.cowUID == plan.cow.uid)
        #expect(!Hex.encode(order.extensionData).contains(Hex.encode(plan.cow.uid)))
        let message = oneTx[1] as! EIP712ValidatedMessage
        #expect(message.digest == plan.oneInch.orderHash)
        #expect(message.digest == (try order.orderHash()))
        // O plano unico: autorizacoes (nonces 3 e 4), a ordem da CoW e a da 1inch. Nada mais (decisao do dono, 07/12/2026: o
        // app nao cancela nada sozinho, e nenhum cancelamento e assinado junto).
        let all = plan.signingPlan.transactions
        #expect(all.count == 4 && plan.prerequisiteCount == 2 && DualLimitOrderPlan.messageCount == 2)
        #expect((all[0] as! EVMTransaction).nonce == 3 && (all[1] as! EVMTransaction).nonce == 4)
        #expect((all[plan.cowSignatureIndex] as! EIP712ValidatedMessage).digest == Array(plan.cow.uid.prefix(32)))
        #expect((all[plan.oneInchSignatureIndex] as! EIP712ValidatedMessage).digest == plan.oneInch.orderHash)
        #expect(plan.oneInchSignatureIndex == all.count - 1)
        #expect(!all.contains { ($0 as? EIP712ValidatedMessage)?.typedData.primaryType == "OrderCancellations" })
        #expect(plan.signingPlan.review.outgoing == plan.cow.signingPlan.review.outgoing)
        #expect(plan.signingPlan.review.transactionCount == 4)
    }

    @Test("Revisao: diz que as duas podem executar e o dobro, e pede o aceite")
    func honestReview() throws {
        let review = try Self.plan().signingPlan.review
        #expect(review.lines.first?.label == "Onde")
        #expect(review.lines.first?.value == "A ordem vai para a CoW e para a 1inch, como duas ordens separadas. As duas podem executar: nesse caso você vende o dobro desta quantidade ao preço limite ou melhor. Se uma executar, a outra continua valendo até o prazo ou até você cancelar.")
        let acknowledgement = try #require(review.acknowledgement)
        #expect(acknowledgement.contains("200") && acknowledgement.contains("USDC"))
        #expect(!review.lines.contains { $0.value.contains("deixa de valer sozinha") || $0.value.contains("saldo inteiro") })
        // Nenhum texto com travessao.
        for line in review.lines { #expect(!line.value.contains("\u{2014}") && !line.label.contains("\u{2014}")) }
        #expect(!acknowledgement.contains("\u{2014}"))
        // A revisao nunca promete cancelamento automatico nem aviso: sem servidor, o aviso nao e garantido, e o dono decide
        // (pedido do dono, 10/12/2026).
        #expect(!review.lines.contains { $0.label == "Cancelamento assinado junto" || $0.label.hasPrefix("Se a 1inch executar") })
        let dualLine = "A outra continua valendo até o prazo ou até você cancelar. A lista de ordens mostra qual ainda vale."
        #expect(review.lines.contains { $0.label == "Se uma executar" && $0.value == dualLine })
        #expect(!review.lines.contains { $0.label == "Quando uma executar" || $0.value.contains("avisa") })
        #expect(review.lines.contains { $0.label == "Cancelar a outra" })
        // Fora da checagem de segundo plano (passphrase, ou o iPhone sem atualizacao em segundo plano): a mesma linha, sem
        // falar em aviso.
        let quiet = try DualLimitPlanner.plan(walletID: Self.wallet, account: try T.account(T.testKey), intent: try Self.intent(),
                                              cowState: Self.cowState(balance: 100_000_000), oneInchState: Self.oneInchState(),
                                              backgroundWatch: false, now: Self.now)
        #expect(quiet.signingPlan.review.lines.contains { $0.label == "Se uma executar" && $0.value == dualLine })
        #expect(!quiet.signingPlan.review.lines.contains { $0.value.contains("avisa") })
        #expect(quiet.signingPlan.review.acknowledgement != nil)
    }

    @Test("Saldo maior que a ordem e outras ordens abertas: aceito (sem regra de saldo inteiro nem de ordem unica)")
    func notWholeBalance() throws {
        let plan = try Self.plan(balance: 1_000_000_000, cowOpen: 300_000_000, oneInchOpen: 200_000_000)
        // A autorizacao de cada livro: a soma das abertas nele com esta, exata.
        let cowApprove = plan.cow.signingPlan.transactions[0] as! EVMTransaction
        let oneApprove = plan.oneInch.signingPlan.transactions[0] as! EVMTransaction
        #expect(cowApprove.data == ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: 400_000_000))
        #expect(oneApprove.data == ERC20.approve(spender: OneInchProtocol.router, amount: 300_000_000))
        #expect(plan.oneInch.signingPlan.review.lines.contains { $0.label == "Outras ordens na 1inch" })
    }

    @Test("Escada: 5 ordens nas duas com quantidades diferentes, cada uma aceita com a autorizacao de cada livro na soma")
    func ladder() throws {
        let amounts: [BigUInt] = [10_000_000, 25_000_000, 40_000_000, 55_000_000, 70_000_000]
        let balance: BigUInt = 200_000_000
        var cowOpen = BigUInt()
        var oneOpen = BigUInt()
        var cowAllowance = BigUInt()
        var oneAllowance = BigUInt()
        var uids = Set<[UInt8]>()
        var hashes = Set<[UInt8]>()
        for (index, amount) in amounts.enumerated() {
            let plan = try Self.plan(balance: balance, cowOpen: cowOpen, oneInchOpen: oneOpen, cowAllowance: cowAllowance,
                                     oneInchAllowance: oneAllowance, amount: amount, slot: UInt64(100 + index))
            // Cada livro autoriza exatamente o que as ordens dele somam: nunca ilimitado, nunca o dobro num livro so.
            let cowApprove = plan.cow.signingPlan.transactions.compactMap { $0 as? EVMTransaction }.first
            let oneApprove = plan.oneInch.signingPlan.transactions.compactMap { $0 as? EVMTransaction }.first
            #expect(cowApprove?.data == ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: cowOpen + amount))
            #expect(oneApprove?.data == ERC20.approve(spender: OneInchProtocol.router, amount: oneOpen + amount))
            try plan.oneInch.order.checkSolo(owner: S.owner)
            #expect(plan.oneInch.order.makingAmount == amount && plan.cow.order.sellAmount == amount)
            uids.insert(plan.cow.uid)
            hashes.insert(plan.oneInch.orderHash)
            cowOpen = cowOpen + amount
            oneOpen = oneOpen + amount
            cowAllowance = cowOpen
            oneAllowance = oneOpen
        }
        #expect(uids.count == 5 && hashes.count == 5)
        // A sexta passaria da soma no saldo, num livro: recusada (cada livro ainda cabe no saldo sozinho).
        #expect(throws: DualLimitRefusal.cow(.insufficientBalance(needed: 210_000_000, available: 200_000_000))) {
            try Self.plan(balance: balance, cowOpen: cowOpen, oneInchOpen: oneOpen, cowAllowance: cowAllowance, oneInchAllowance: oneAllowance,
                          amount: 10_000_000, slot: 200)
        }
    }

    @Test("Recusa: a soma de um livro so passa do saldo, compra de nativo, rede sem as duas")
    func otherRefusals() throws {
        #expect(throws: DualLimitRefusal.cow(.insufficientBalance(needed: 100_000_001, available: 100_000_000))) {
            try Self.plan(balance: 100_000_000, oneInchOpen: 1)
        }
        #expect(throws: DualLimitRefusal.cow(.insufficientBalance(needed: 100_000_001, available: 100_000_000))) {
            try Self.plan(balance: 100_000_000, cowOpen: 1)
        }
        let account = try T.account(T.testKey)
        #expect(throws: DualLimitRefusal.nativeBuyNotSupported) {
            try DualLimitPlanner.plan(walletID: Self.wallet, account: account, intent: try Self.intent(buy: .native(.base)),
                                      cowState: Self.cowState(balance: 100_000_000), oneInchState: Self.oneInchState(), now: Self.now)
        }
    }

    @Test("Recusa: taxa das duas nao cabe no saldo nativo")
    func refusesWithoutGas() throws {
        let account = try T.account(T.testKey)
        #expect(throws: (any Error).self) {
            try DualLimitPlanner.plan(walletID: Self.wallet, account: account, intent: try Self.intent(),
                                      cowState: Self.cowState(balance: 100_000_000, native: 1), oneInchState: Self.oneInchState(), now: Self.now)
        }
    }

    @Test("O cancelamento da CoW: os bytes da assinatura iguais ao vetor independente (ethers 6), na Ethereum e na Base")
    func cancellationVector() throws {
        // Vetor gerado fora do repositorio (cow-cancel/vetor.cjs): TypedDataEncoder e Wallet.signTypedData do ethers 6, chave 0x46...46.
        let owner = try T.account(T.testKey).address
        #expect(owner.checksummed == "0x9d8A62f656a8d1615C1294fd71e9CFb3E4855A4F")
        let uid = [UInt8](repeating: 0x11, count: 32) + owner.bytes + [0x69, 0x55, 0xb9, 0x00]
        let vectors: [(Chain, String, String)] = [
            (.ethereum, "66516c8279b72634f9ea0cff89cbc165e42379da76f0f1c694e6d2d5f08f280b",
             "44f43c5f45d1a50c20930afba9f0460f75fda9ce1957b7355d368974f65ecd2365a3ac64469b78829b7faf2b47ed325caf2e91b683d4df495e052aaf2972ac741b"),
            (.base, "40c237304a507c31533e6a4c8108ac9b4f08b8fde081355246e23c809ebc24af",
             "436ccfd6b6920fc657d4e522a9ab3ca4eb3b9622b9d4292b82b3bcc38190b253023786df94d3eb4b2feadd10362ffceb6eed3514df815614361c3eed3612010d1c"),
        ]
        #expect(Hex.encode(Hash.keccak256(Array(CoWProtocol.cancellationsEncodedType.utf8))) == "4c89efb91ae246f78d2fe68b47db2fa1444a121a4f2dc3fda7a5a408c2e3588e")
        for (chain, digest, signature) in vectors {
            let message = try EIP712ValidatedMessage(CoWPlanner.cancellationTypedData(chain: chain, uids: [uid]), chain: chain,
                                                     account: try T.account(T.testKey), allowlist: [CoWPlanner.cancellationRule(chain: chain)])
            #expect(Hex.encode(message.digest) == digest, "\(chain.id)")
            let signed = try message.assemble(with: [T.sign(message.digest, key: T.testKey)])
            #expect(Hex.encode(signed.raw) == signature, "\(chain.id)")
        }
    }

    @Test("Faixas: uma por ordem, bit 0; preenchida e cancelada se distinguem na rede")
    func slots() throws {
        #expect(OneInchNonces.nonce(slot: 7) == 7 << 8)
        #expect(OneInchNonces.state(ofWord: 0) == .open)
        #expect(OneInchNonces.state(ofWord: 2) == .open)
        #expect(OneInchNonces.state(ofWord: 1) == .filled)
        #expect(OneInchNonces.state(ofWord: 3) == .cancelled)
        #expect(OneInchNonces.state(ofWord: 5) == .endedElsewhere)
        for _ in 0..<100 { #expect(OneInchNonces.slotRange.contains(try OneInchNonces.randomSlot())) }
        let account = try T.account(T.testKey)
        #expect(throws: DualLimitRefusal.slotInUse) {
            try DualLimitPlanner.plan(walletID: Self.wallet, account: account, intent: try Self.intent(),
                                      cowState: Self.cowState(balance: 100_000_000), oneInchState: Self.oneInchState(word: 2), now: Self.now)
        }
        #expect(throws: DualLimitRefusal.slotInUse) {
            try DualLimitPlanner.plan(walletID: Self.wallet, account: account, intent: try Self.intent(),
                                      cowState: Self.cowState(balance: 100_000_000), oneInchState: Self.oneInchState(slot: 0), now: Self.now)
        }
    }

    @Test("Cancelar na 1inch: uma transacao, bits 0 e 1 de cada faixa; ordem de outro dono recusada")
    func cancellation() throws {
        let account = try T.account(T.testKey)
        let one = try DualLimitPlanner.plan(walletID: Self.wallet, account: account, intent: try Self.intent(),
                                            cowState: Self.cowState(balance: 100_000_000), oneInchState: Self.oneInchState(slot: 7), now: Self.now)
        let two = try DualLimitPlanner.plan(walletID: Self.wallet, account: account, intent: try Self.intent(),
                                            cowState: Self.cowState(balance: 100_000_000), oneInchState: Self.oneInchState(slot: 900), now: Self.now)
        let orders = [(order: one.oneInch.order, hash: one.oneInch.orderHash), (order: two.oneInch.order, hash: two.oneInch.orderHash)]
        let plan = try DualLimitPlanner.planOneInchCancellation(walletID: Self.wallet, account: account, chain: .base, orders: orders,
                                                                state: Self.network(), now: Self.now)
        let tx = plan.transactions.first as! EVMTransaction
        #expect(plan.transactions.count == 1)
        #expect(tx.to == OneInchProtocol.router && tx.value.isZero)
        #expect(Array(tx.data.prefix(4)) == (try ABI.selector("cancelOrders(uint256[],bytes32[])")))
        #expect(tx.data == (try OneInchNonces.cancelCall(orders: orders.map { (traits: $0.order.makerTraits, hash: $0.hash) })))
        #expect(OneInchProtocol.nonce(ofTraits: OneInchNonces.markerTraits(slot: 900)) == 900 << 8 | 1)

        let stranger = try T.account("0101010101010101010101010101010101010101010101010101010101010101")
        #expect(throws: DualLimitRefusal.oneInch(.receiverNotOwner)) {
            try DualLimitPlanner.planOneInchCancellation(walletID: Self.wallet, account: stranger, chain: .base, orders: orders,
                                                         state: Self.network(), now: Self.now)
        }
    }

    @Test("So a 1inch: extensao FeeTaker sem predicado, conferencia propria, recusa traits alterados")
    func soloOrder() throws {
        let account = try T.account(T.testKey)
        let plan = try DualLimitPlanner.planSolo(walletID: Self.wallet, account: account, intent: try Self.intent(), state: Self.oneInchState(),
                                                 sellTokenState: EVMTokenState(contractHasCode: true, balance: 500_000_000), now: Self.now)
        #expect(plan.cowUID == nil)
        #expect(plan.order.receiver == OneInchProtocol.feeTaker && plan.order.payee == S.owner)
        #expect(OneInchProtocol.decodeExtension(plan.order.extensionData)?[4] == [])
        try plan.order.checkSolo(owner: S.owner)
        // Sem a pos-interacao (bit 251) a FeeTaker nao repassaria a compra: recusado.
        let tampered = OneInchOrder(chain: plan.order.chain, salt: plan.order.salt, maker: plan.order.maker, receiver: plan.order.receiver,
                                    makerAsset: plan.order.makerAsset, takerAsset: plan.order.takerAsset, makingAmount: plan.order.makingAmount,
                                    takingAmount: plan.order.takingAmount, makerTraits: plan.order.makerTraits - OneInchProtocol.bit(251),
                                    extensionData: plan.order.extensionData)
        #expect(throws: OneInchError.unexpectedTraits) { try tampered.checkSolo(owner: S.owner) }
    }
}

/// O livro da ordem limite nova (pedido do dono, 07/12/2026): nas duas por padrao, e so a CoW quando a ordem nao pode ir nas
/// duas. A mesma regra no iOS (`TradeView`) e no Android (`Troca`), e a tela marca o livro que vale de fato.
@Suite("Ordem limite: o livro padrao e quando ele volta a ser so a CoW", .oneInchOn)
struct LimitOrderVenueDefaultTests {
    static let usdc = TokenRegistry.tokens.first { $0.chainID == Chain.base.id && $0.symbol == "USDC" }!
    static let weth = TokenRegistry.tokens.first { $0.chainID == Chain.base.id && $0.symbol == "WETH" }!

    @Test("O padrao e nas duas, e numa rede com as duas, um par de tokens e a carteira quente, vale nas duas")
    func defaultIsBoth() {
        #expect(LimitOrderVenue.preferred == .both)
        let venue = LimitOrderVenue.effective(.preferred, chain: .base, sell: Self.usdc, buy: Self.weth, cold: false)
        #expect(venue == .both)
        #expect(LimitOrderVenue.options(chain: .base, sell: Self.usdc, buy: Self.weth, cold: false) == [.both, .oneInch, .cow])
        // Vender a nativa vai nas duas (o plano embrulha), mas nao so na 1inch.
        #expect(LimitOrderVenue.options(chain: .base, sell: .native(.base), buy: Self.usdc, cold: false) == [.both, .cow])
        // A escolha do dono vale quando a ordem a aceita.
        #expect(LimitOrderVenue.effective(.oneInch, chain: .base, sell: Self.usdc, buy: Self.weth, cold: false) == .oneInch)
        #expect(LimitOrderVenue.effective(.cow, chain: .base, sell: Self.usdc, buy: Self.weth, cold: false) == .cow)
    }

    @Test("A Escalibur Cold: so a CoW")
    func coldFallsBack() {
        #expect(LimitOrderVenue.effective(.preferred, chain: .base, sell: Self.usdc, buy: Self.weth, cold: true) == .cow)
        #expect(LimitOrderVenue.options(chain: .base, sell: Self.usdc, buy: Self.weth, cold: true) == [.cow])
    }

    @Test("Rede sem a 1inch (a Plasma tem so a CoW; o XRP Ledger, nenhuma das duas): so a CoW")
    func chainWithoutOneInch() throws {
        let plasma = try #require(Chain.all.first { $0.evmChainID == 9745 })
        #expect(!OneInchProtocol.supports(plasma))
        #expect(LimitOrderVenue.effective(.preferred, chain: plasma, sell: nil, buy: nil, cold: false) == .cow)
        #expect(LimitOrderVenue.effective(.both, chain: .xrpl, sell: nil, buy: nil, cold: false) == .cow)
    }

    @Test("O par que nao vai nas duas (comprar a moeda nativa): so a CoW; nao marca nas duas")
    func nativeBuyFallsBack() {
        #expect(LimitOrderVenue.effective(.preferred, chain: .base, sell: Self.usdc, buy: .native(.base), cold: false) == .cow)
        #expect(LimitOrderVenue.options(chain: .base, sell: Self.usdc, buy: .native(.base), cold: false) == [.cow])
        #expect(LimitOrderVenue.effective(.oneInch, chain: .base, sell: Self.usdc, buy: .native(.base), cold: false) == .cow)
    }

    @Test("Editar uma ordem so da CoW: continua so na CoW")
    func editingStaysOnCoW() {
        #expect(LimitOrderVenue.effective(.preferred, chain: .base, sell: Self.usdc, buy: Self.weth, cold: false, editing: true) == .cow)
        #expect(LimitOrderVenue.options(chain: .base, sell: Self.usdc, buy: Self.weth, cold: false, editing: true) == [.cow])
    }
}
