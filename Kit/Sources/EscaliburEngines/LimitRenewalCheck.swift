import EscaliburChains
import EscaliburCore
import Foundation

// "Refazer quando vencer" em qualquer livro (pedido do dono, 29/11/2026): a ordem so na CoW, so na 1inch e nas duas. O
// registro e o mesmo no iOS e no Android (`LimitRenewal`); o que sobra para refazer e decidido pela rede, nunca so por uma API.

/// Uma ordem limite que o dono pediu para refazer quando vencer. Sem servidor, e com a chave so no aparelho, nada refaz a
/// ordem sozinho: quem assina e o dono. O app guarda os dados da ordem nos metadados cifrados (rede, ativos, valor, preco e
/// prazo; nada de segredo), avisa quando o prazo acaba e, na abertura seguinte, pergunta se refaz.
public struct LimitRenewal: Codable, Equatable, Hashable, Identifiable, Sendable {
    /// O id que o envio devolveu primeiro: o UID da CoW (so na CoW e nas duas), o hash da ordem da 1inch (so na 1inch).
    public let orderID: String
    public let walletID: UUID
    public let chainID: String
    public let sellAssetID: String
    public let buyAssetID: String
    public let amountIn: BigUInt
    public let minimumOut: BigUInt
    public let validFor: TimeInterval
    public let expiresAt: Date
    /// Onde a ordem estava. nil: a CoW (os registros de antes deste campo).
    public var venue: LimitOrderVenue?
    /// Nas duas: o hash da ordem irma na 1inch.
    public var oneInchHash: String?
    /// Na 1inch (so nela ou nas duas): a faixa do invalidador da ordem, onde a rede diz se ela foi preenchida ou cancelada.
    public var oneInchSlot: UInt64?

    public var id: String { orderID }
    /// O livro, com o registro antigo na CoW.
    public var book: LimitOrderVenue { venue ?? .cow }

    public init(orderID: String, walletID: UUID, chainID: String, sellAssetID: String, buyAssetID: String, amountIn: BigUInt,
                minimumOut: BigUInt, validFor: TimeInterval, expiresAt: Date, venue: LimitOrderVenue? = nil, oneInchHash: String? = nil,
                oneInchSlot: UInt64? = nil) {
        self.orderID = orderID
        self.walletID = walletID
        self.chainID = chainID
        self.sellAssetID = sellAssetID
        self.buyAssetID = buyAssetID
        self.amountIn = amountIn
        self.minimumOut = minimumOut
        self.validFor = validFor
        self.expiresAt = expiresAt
        self.venue = venue
        self.oneInchHash = oneInchHash
        self.oneInchSlot = oneInchSlot
    }

    /// O registro desta ordem, do plano enviado e dos ids que o motor devolveu (`submit`). O livro sai do que foi de fato
    /// criado: a dupla que ficou so na CoW (a 1inch recusou ou nao respondeu) e registrada como da CoW. O prazo vem da propria
    /// ordem: o `validTo` da CoW (os 4 ultimos bytes do UID de 56 bytes), a expiracao gravada nos traits da 1inch; o hash de 32
    /// bytes da 1inch nunca e lido como UID. nil quando nada confere.
    public init?(plan: SigningPlan?, ids: [String], request: LimitOrderRequest) {
        guard let first = ids.first else { return nil }
        let validFor = request.validFor ?? CoWProtocol.untilCancelledValidity
        func make(_ expiresAt: Date, venue: LimitOrderVenue?, hash: String?, slot: UInt64?) -> LimitRenewal {
            LimitRenewal(orderID: first, walletID: request.walletID, chainID: request.chain.id, sellAssetID: request.sell.id,
                         buyAssetID: request.buy.id, amountIn: request.amountIn, minimumOut: request.minimumOut, validFor: validFor,
                         expiresAt: expiresAt, venue: venue, oneInchHash: hash, oneInchSlot: slot)
        }
        let cowValidTo = Self.cowValidTo(first)
        if let oneInch = plan.flatMap(Self.oneInchOrder), ids.contains(where: { $0.lowercased() == oneInch.hash }) {
            if let cowValidTo, ids.count >= 2, ids[1].lowercased() == oneInch.hash {
                self = make(Date(timeIntervalSince1970: TimeInterval(cowValidTo)), venue: .both, hash: ids[1], slot: oneInch.slot)
                return
            }
            guard first.lowercased() == oneInch.hash else { return nil }
            self = make(Date(timeIntervalSince1970: TimeInterval(oneInch.expiration)), venue: .oneInch, hash: nil, slot: oneInch.slot)
            return
        }
        guard let cowValidTo else { return nil }
        self = make(Date(timeIntervalSince1970: TimeInterval(cowValidTo)), venue: nil, hash: nil, slot: nil)
    }

    /// O `validTo` de um UID da CoW (56 bytes, hex com `0x`). Outro tamanho, nil.
    static func cowValidTo(_ id: String) -> UInt32? {
        guard id.hasPrefix("0x"), let uid = Hex.decode(id), uid.count == CoWProtocol.uidLength else { return nil }
        return CoWProtocol.validTo(ofUID: uid)
    }

    /// A ordem da 1inch do plano (a mensagem EIP-712 do dominio da 1inch): o hash, a faixa e a expiracao, dos traits assinados.
    static func oneInchOrder(_ plan: SigningPlan) -> (hash: String, slot: UInt64, expiration: UInt64)? {
        for case let message as EIP712ValidatedMessage in plan.transactions {
            guard message.typedData.domain["name"] == .string(OneInchProtocol.domainName) else { continue }
            let traits: BigUInt?
            switch message.typedData.message["makerTraits"] {
            case .string(let text)?, .number(let text)?: traits = BigUInt(decimal: text)
            default: traits = nil
            }
            guard let traits else { return nil }
            return (Hex.encode(message.digest, prefix: true).lowercased(), OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: traits)),
                    OneInchProtocol.expiration(ofTraits: traits))
        }
        return nil
    }
}

/// O que sobra de uma ordem vencida, pela rede.
public enum LimitRenewalLeft: Equatable, Sendable {
    /// A rede nao respondeu: o registro fica, e a pergunta vem depois. Nunca se adivinha.
    case unknown
    /// Ainda vale.
    case open
    /// Terminou (`executed`: preenchida inteira; senao cancelada ou encerrada por fora): o registro sai, sem pergunta.
    case done(executed: Bool)
    /// Venceu com isto a vender: a pergunta de refazer, com quanto ja tinha saido (de 0 a 1).
    case redo(remaining: BigUInt, filledFraction: Double)
}

extension TradeEngine {
    /// O que sobra para refazer de `record`, vencida, lido na rede:
    /// - so na CoW: o andamento da ordem, como sempre;
    /// - so na 1inch (tudo ou nada): a faixa do invalidador; preenchida ou cancelada, nada; aberta depois do prazo (com a folga
    ///   do bloco, `SignedOrders.expiryMargin`), o valor inteiro;
    /// - nas duas: a faixa da 1inch preenchida, nada; senao, o que falta da CoW (cancelada na rede, nada).
    public func renewalLeft(_ record: LimitRenewal, account: DerivedAccount, now: Date = Date()) async -> LimitRenewalLeft {
        switch record.book {
        case .cow:
            guard let progress = try? await orderProgress(id: record.orderID, account: account) else { return .unknown }
            return Self.left(progress, amountIn: record.amountIn)
        case .oneInch:
            guard let slot = record.oneInchSlot, let state = try? await oneInchSlotState(account: account, slot: slot) else { return .unknown }
            switch state {
            case .filled: return .done(executed: true)
            case .cancelled, .endedElsewhere: return .done(executed: false)
            case .open:
                guard now >= record.expiresAt.addingTimeInterval(SignedOrders.expiryMargin) else { return .open }
                return record.amountIn.isZero ? .done(executed: false) : .redo(remaining: record.amountIn, filledFraction: 0)
            }
        case .both:
            if let slot = record.oneInchSlot {
                guard let state = try? await oneInchSlotState(account: account, slot: slot) else { return .unknown }
                if state == .filled { return .done(executed: true) }
            }
            guard let progress = try? await orderProgress(id: record.orderID, account: account) else { return .unknown }
            return Self.left(progress, amountIn: record.amountIn)
        }
    }

    /// O andamento da CoW como o que sobra: preenchida ou cancelada, nada; aberta, espera; vencida, o que falta vender.
    static func left(_ progress: OrderProgress, amountIn: BigUInt) -> LimitRenewalLeft {
        switch progress.state {
        case .filled: return .done(executed: true)
        case .cancelled: return .done(executed: false)
        case .open: return .open
        case .expired:
            let remaining = amountIn - min(progress.soldSell, amountIn)
            return remaining.isZero ? .done(executed: true) : .redo(remaining: remaining, filledFraction: progress.fraction)
        }
    }
}
