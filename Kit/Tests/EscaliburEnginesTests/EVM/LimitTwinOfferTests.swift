@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburEngines

/// O botao "Criar tambem na 1inch / na CoW" da folha da ordem (`LimitTwinOffer`, pedido do dono em 14/12/2026): so a ordem
/// aberta num livro so, inteira, com tempo de sobra, num par que os dois livros aceitam, numa carteira que assina no aparelho.
/// A mesma regra no iOS e no Android; o motor confere de novo (`LimitTwinEngineTests`).
@Suite("Gemea criada depois: o botao e o pedido", .oneInchOn)
struct LimitTwinOfferTests {
    typealias F = EVMTradeFixtures
    typealias E = EVMOneInchEngineTests

    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let wallet = UUID()

    static var owner: EVMAddress { get throws { try EVMAddress(EVMTestAccounts.testAccount(on: .base).address) } }

    static func uid(validTo: UInt32) throws -> String {
        Hex.encode([UInt8](repeating: 0xC0, count: 32) + (try Self.owner).bytes + withUnsafeBytes(of: validTo.bigEndian, Array.init), prefix: true)
    }

    static let hash = "0x" + String(repeating: "ab", count: 32)

    /// Uma ordem aberta de 100 USDC por 0,04 WETH na Base, inteira, vista por uma fonte, que vence em `expiresIn`.
    static func order(_ venue: LimitOrderVenue, chain: Chain = .base, sell: String = F.usdc.id, buy: String = E.weth.id,
                      remaining: BigUInt = F.amount, minimum: BigUInt = E.minimumOut, total: BigUInt?? = .none, received: BigUInt?? = .none,
                      expiresIn: TimeInterval? = 3 * 86_400, sources: Int = 1) throws -> OpenOrder {
        let expires = expiresIn.map { Self.now.addingTimeInterval($0) }
        let id = venue == .cow ? try Self.uid(validTo: UInt32(expires?.timeIntervalSince1970 ?? 0)) : Self.hash
        return OpenOrder(id: id, chain: chain, sellAssetID: sell, buyAssetID: buy, remainingSell: remaining, minimumBuy: minimum,
                         expiresAt: expires, sources: sources, cancellations: venue == .cow ? [.offchain, .onchain] : [.onchain],
                         totalSell: total ?? remaining, receivedBuy: received ?? 0, venue: venue)
    }

    static func missing(_ order: OpenOrder, canSign: Bool = true, cold: Bool = false,
                        support: LimitOrderPairSupport? = .open) -> LimitOrderVenue? {
        LimitTwinOffer.missingVenue(of: order, canSign: canSign, cold: cold, cowSupport: support, now: Self.now)
    }

    @Test("A ordem simples elegivel: a da CoW ganha a 1inch (com ou sem resposta da CoW); a da 1inch ganha a CoW so com a CoW aberta")
    func eligible() throws {
        let cow = try Self.order(.cow)
        #expect(Self.missing(cow) == .oneInch)
        // A CoW ja tem a ordem: o que ela diz do par nao conta.
        for support: LimitOrderPairSupport? in [nil, .open, .cowRefuses, .transferFeeOnSell] {
            #expect(Self.missing(cow, support: support) == .oneInch, "\(String(describing: support))")
        }
        // Menos o comprado com taxa, ou sem a taxa conferida (15/12/2026): a 1inch nunca executaria a gemea.
        for support: LimitOrderPairSupport? in [.transferFee, .transferFeeUnchecked, .transferFeeCoWOnly, .transferFeeUncheckedCoWOnly,
                                                .transferFeeUncheckable, .transferFeeUncheckableToken, .transferFeeUncheckableCoWOnly] {
            #expect(Self.missing(cow, support: support) == nil, "\(String(describing: support))")
        }
        let oneInch = try Self.order(.oneInch)
        #expect(Self.missing(oneInch, support: .open) == .cow)
        for support: LimitOrderPairSupport? in [nil, .cowRefuses, .transferFeeOnSell, .transferFee, .transferFeeUnchecked, .transferFeeCoWOnly,
                                                .transferFeeUncheckedCoWOnly, .transferFeeUncheckable, .transferFeeUncheckableToken,
                                                .transferFeeUncheckableCoWOnly] {
            #expect(Self.missing(oneInch, support: support) == nil, "\(String(describing: support))")
        }
        // As duas juntas nunca.
        #expect(Self.missing(try Self.order(.both)) == nil)
        // O texto do botao.
        #expect(LimitTwinOffer.title(for: .oneInch) == "Criar também na 1inch")
        #expect(LimitTwinOffer.title(for: .cow) == "Criar também na CoW")
        #expect(LimitTwinOffer.title(for: .both) == nil)
        for text in [LimitTwinOffer.createOnOneInch, LimitTwinOffer.createOnCoW, LimitTwinOffer.changed, LimitTwinOffer.notChecked,
                     LimitTwinOffer.alreadyTwinned, LimitTwinOffer.tooLate] {
            #expect(!text.contains("\u{2014}") && !text.contains("\u{2013}"))
        }
    }

    @Test("Sem botao: a ordem que ja e um par, que executou em parte, sem total, sem fonte, recusada pelo livro")
    func notAnOpenSingleOrder() throws {
        for venue in [LimitOrderVenue.cow, .oneInch] {
            var sibling = try Self.order(venue)
            sibling.siblingID = venue == .cow ? Self.hash : try Self.uid(validTo: 1_800_100_000)
            #expect(Self.missing(sibling) == nil, "\(venue) siblingID")
            for mark: OpenOrder.TwinMark in [.bothOpen, .stillValidOnOneInch, .oneInchFilledCowOpen, .cowFilledTwinOpen, .executedTwin,
                                             .oneInchClosedChecking, .cowCancelledUnknown] {
                var twin = try Self.order(venue)
                twin.twin = mark
                #expect(Self.missing(twin) == nil, "\(venue) \(mark)")
            }
            // Executou em parte: o que falta e menos que o total, ou ja entrou algo.
            #expect(Self.missing(try Self.order(venue, remaining: F.amount - 1, total: .some(F.amount))) == nil, "\(venue) parcial")
            #expect(Self.missing(try Self.order(venue, received: .some(1))) == nil, "\(venue) recebido")
            // Sem o total (ordem guardada sem andamento): nao se sabe se e inteira.
            #expect(Self.missing(try Self.order(venue, total: .some(nil))) == nil, "\(venue) sem total")
            // Sem o recebido: conta como nada recebido.
            #expect(Self.missing(try Self.order(venue, received: .some(nil))) != nil, "\(venue) sem recebido")
            // Sem fonte (a ordem assinada guardada) ou recusada pelo livro.
            #expect(Self.missing(try Self.order(venue, sources: 0)) == nil, "\(venue) sem fonte")
            var refused = try Self.order(venue)
            refused.refusedByBook = true
            #expect(Self.missing(refused) == nil, "\(venue) recusada")
            // Nada a vender, ou minimo zero.
            #expect(Self.missing(try Self.order(venue, remaining: 0, total: .some(0))) == nil, "\(venue) zero")
            #expect(Self.missing(try Self.order(venue, minimum: 0)) == nil, "\(venue) minimo zero")
        }
    }

    @Test("Sem botao: vender ou comprar a moeda nativa, de um lado ou do outro")
    func nativeEitherSide() throws {
        let native = Asset.native(.base).id
        for venue in [LimitOrderVenue.cow, .oneInch] {
            #expect(Self.missing(try Self.order(venue, sell: native)) == nil, "\(venue) vende nativa")
            #expect(Self.missing(try Self.order(venue, buy: native)) == nil, "\(venue) compra nativa")
        }
        // A WETH (embrulhada) e um token: vale.
        #expect(Self.missing(try Self.order(.cow, sell: E.weth.id, buy: F.usdc.id)) == .oneInch)
        // Um ativo fora da lista (sem `Asset`): nao se sabe o par.
        #expect(Self.missing(try Self.order(.cow, buy: "base:0x0000000000000000000000000000000000000001")) == nil)
    }

    @Test("Sem botao: menos de 1 hora, alem de 364 dias, sem prazo, prazo fracionario")
    func deadline() throws {
        for venue in [LimitOrderVenue.cow, .oneInch] {
            #expect(Self.missing(try Self.order(venue, expiresIn: 3_600)) != nil, "\(venue) 1 hora")
            #expect(Self.missing(try Self.order(venue, expiresIn: 3_599)) == nil, "\(venue) menos de 1 hora")
            #expect(Self.missing(try Self.order(venue, expiresIn: 60)) == nil, "\(venue) 1 minuto")
            #expect(Self.missing(try Self.order(venue, expiresIn: -60)) == nil, "\(venue) vencida")
            #expect(Self.missing(try Self.order(venue, expiresIn: CoWProtocol.untilCancelledValidity)) != nil, "\(venue) 364 dias")
            #expect(Self.missing(try Self.order(venue, expiresIn: CoWProtocol.untilCancelledValidity + 1)) == nil, "\(venue) alem de 364 dias")
            #expect(Self.missing(try Self.order(venue, expiresIn: nil)) == nil, "\(venue) sem prazo")
            #expect(Self.missing(try Self.order(venue, expiresIn: 86_400.5)) == nil, "\(venue) fracionario")
        }
    }

    @Test("Sem botao: quem nao assina no aparelho, a fria, a rede sem os dois livros, fora da EVM")
    func signerAndChain() throws {
        for venue in [LimitOrderVenue.cow, .oneInch] {
            let order = try Self.order(venue)
            #expect(Self.missing(order, canSign: false) == nil, "\(venue) so leitura")
            #expect(Self.missing(order, cold: true) == nil, "\(venue) fria")
            // A 1inch desligada: nenhuma rede tem as duas.
            let off = OneInchProtocol.$enabledForTesting.withValue(false) { Self.missing(order) }
            #expect(off == nil, "\(venue) 1inch desligada")
        }
        // A Plasma: so a CoW (USDT -> USDC, da lista).
        let plasma = try #require(Chain.all.first { $0.evmChainID == 9745 })
        let usdt = try #require(TokenRegistry.find(chainID: plasma.id, contract: "0xB8CE59FC3717ada4C02eaDF9682A9e934F625ebb"))
        let usdc = try #require(TokenRegistry.find(chainID: plasma.id, contract: "0x2d661C89D812261039AF9764eceaAee884f5F67F"))
        let onPlasma = try Self.order(.cow, chain: plasma, sell: usdt.id, buy: usdc.id)
        #expect(onPlasma.sell != nil && onPlasma.buy != nil)
        #expect(Self.missing(onPlasma) == nil)
        // Fora da EVM (o XRP Ledger): nunca.
        let ledger = OpenOrder(id: "1", chain: .xrpl, sellAssetID: Asset.native(.xrpl).id, buyAssetID: Asset.native(.xrpl).id, remainingSell: 1,
                               minimumBuy: 1, expiresAt: Self.now.addingTimeInterval(86_400), sources: 1, cancellations: [.onchain], totalSell: 1,
                               receivedBuy: 0)
        #expect(Self.missing(ledger) == nil)
    }

    // MARK: O pedido

    @Test("O pedido: a venda e o minimo da ordem, o livro que falta, a ordem como alvo, sem prazo proprio, com os registros da 1inch")
    func request() throws {
        let account = try EVMTestAccounts.testAccount(on: .base)
        let record = OneInchOrderRecord(order: try Self.someOneInchOrder(), orderHash: [UInt8](repeating: 0xab, count: 32), cowUID: nil,
                                        walletID: Self.wallet)
        let cow = try Self.order(.cow)
        let toOneInch = try #require(LimitTwinOffer.request(for: cow, walletID: Self.wallet, account: account, canSign: true, cold: false,
                                                            cowSupport: nil, oneInchRecords: [record], backgroundWatch: false, now: Self.now))
        #expect(toOneInch.walletID == Self.wallet && toOneInch.chain.id == Chain.base.id && toOneInch.account.address == account.address)
        #expect(toOneInch.sell == F.usdc && toOneInch.buy == E.weth)
        #expect(toOneInch.amountIn == cow.remainingSell && toOneInch.minimumOut == cow.minimumBuy)
        #expect(toOneInch.venue == .oneInch && toOneInch.twinOf == .cow(uid: cow.id) && toOneInch.validFor == nil)
        #expect(toOneInch.oneInchRecords == [record] && toOneInch.backgroundWatch == false)
        // Nunca editar, renovar, a lista da fria ou a fria.
        #expect(toOneInch.replacing == nil && toOneInch.batch == nil && !toOneInch.signsOnColdDevice && toOneInch.replacingOneInchSlot == nil)

        let oneInch = try Self.order(.oneInch)
        let toCoW = try #require(LimitTwinOffer.request(for: oneInch, walletID: Self.wallet, account: account, canSign: true, cold: false,
                                                        cowSupport: .open, oneInchRecords: [record], backgroundWatch: true, now: Self.now))
        #expect(toCoW.venue == .cow && toCoW.twinOf == .oneInch(hash: Self.hash) && toCoW.validFor == nil)
        #expect(toCoW.amountIn == oneInch.remainingSell && toCoW.minimumOut == oneInch.minimumBuy && toCoW.oneInchRecords == [record])
        #expect(toCoW.backgroundWatch)
    }

    @Test("Sem pedido: quando o botao nao aparece, ou a conta e de outra rede")
    func noRequest() throws {
        let account = try EVMTestAccounts.testAccount(on: .base)
        func request(_ order: OpenOrder, account: DerivedAccount, support: LimitOrderPairSupport? = .open, canSign: Bool = true,
                     cold: Bool = false) -> LimitOrderRequest? {
            LimitTwinOffer.request(for: order, walletID: Self.wallet, account: account, canSign: canSign, cold: cold, cowSupport: support,
                                   oneInchRecords: [], backgroundWatch: true, now: Self.now)
        }
        #expect(request(try Self.order(.oneInch), account: account, support: nil) == nil)
        #expect(request(try Self.order(.cow), account: account, canSign: false) == nil)
        #expect(request(try Self.order(.cow), account: account, cold: true) == nil)
        #expect(request(try Self.order(.cow, expiresIn: 1_800), account: account) == nil)
        var paired = try Self.order(.cow)
        paired.siblingID = Self.hash
        #expect(request(paired, account: account) == nil)
        // A conta de outra rede (a mesma chave na Arbitrum).
        let arbitrum = try EVMTestAccounts.testAccount(on: .arbitrum)
        #expect(request(try Self.order(.cow), account: arbitrum) == nil)
        #expect(request(try Self.order(.oneInch), account: arbitrum) == nil)
        // A mesma ordem com a conta desta rede: sai.
        #expect(request(try Self.order(.cow), account: account) != nil)
    }

    /// Uma ordem da 1inch qualquer deste dono, so para o registro que o pedido leva.
    static func someOneInchOrder() throws -> OneInchOrder {
        let owner = try Self.owner
        let intent = try CoWLimitOrderIntent(owner: owner, sell: .token(F.usdcToken), buy: .token(EVMToken(chain: .base, contract: try EVMAddress("0x4200000000000000000000000000000000000006"), symbol: "WETH", decimals: 18)),
                                             sellAmount: F.amount, buyAmount: E.minimumOut, validFor: 86_400, partiallyFillable: false)
        let fee = try OneInchFeeTerms(feeBps: 30, whitelistDiscountPercent: 0, whitelist: [try EVMAddress("0x9c4dffb4f7e8217a8ac0555d67e125f8769284ba")])
        return try OneInchOrder(solo: intent, sellToken: F.usdcToken.contract, buyToken: try EVMAddress("0x4200000000000000000000000000000000000006"),
                                validTo: 1_800_086_400, nonce: OneInchNonces.nonce(slot: 7), fee: fee)
    }
}
