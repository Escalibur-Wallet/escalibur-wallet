import EscaliburChains
import EscaliburCore
import Foundation

/// Os montadores do pedido de Tron, XRP Ledger e Stellar (PEDIDO-FORMATO 4.4 e 4.5), a porta do `tron.sign_tx`, do
/// `ripple.sign_tx` e do `stellar.sign_tx` do trezorlib sobre a transacao que o planejador do app ja validou.
///
/// Nas tres o aparelho NAO recebe os bytes da transacao: recebe os campos e serializa ele mesmo antes de assinar. Por isso
/// cada montador so aceita a transacao que o aparelho reconstroi byte a byte igual a do app (os campos que a base conhece,
/// e nada alem), e recusa o resto antes de qualquer toque (`ColdOrderError.unsupported`). A prova de que ficou igual e a
/// conferencia do toque 2 (`ColdOrderCheck`): a assinatura tem de valer para o digesto que o APP calculou, com a chave
/// guardada da conta; no XRP, a transacao serializada pelo aparelho tambem tem de ser a do app, byte a byte.
public enum ColdTronOrder {
    /// O pedido de um envio de TRX (`TransferContract`) ou de token TRC-20 (`TriggerSmartContract`): a abertura
    /// `TronSignTx` com os campos do raw e o contrato como a primeira (e unica) leitura da sequencia.
    public static func build(_ tx: TronTransaction, display: ColdOrderDisplay) throws -> ColdOrder {
        let raw = tx.raw
        // O aparelho escreve `timestamp`, `expiration` e o valor sempre (proto2, campos obrigatorios); o app omite o zero
        // (proto3). So com eles diferentes de zero os dois raws sao iguais.
        guard raw.timestamp > 0, raw.expiration > 0 else { throw ColdOrderError.unsupported(Chain.tron.id) }
        guard raw.memo.count <= 256, let feeLimit = raw.feeLimit.uint64 else { throw ColdOrderError.unsupported(Chain.tron.id) }
        let opening = ColdWireMessage(.tronSignTx) { w in
            w.repeatedUInt32(1, tx.path.components)
            w.bytes(2, raw.refBlockBytes)
            w.bytes(3, raw.refBlockHash)
            w.uint(4, UInt64(raw.expiration))
            // Vazio nao vai: o aparelho escreveria o campo 10 vazio no raw, e o app nao escreve.
            w.bytes(5, raw.memo.isEmpty ? nil : raw.memo)
            w.uint(6, UInt64(raw.timestamp))
            w.uint(7, feeLimit == 0 ? nil : feeLimit)
            w.bool(8, false)
        }
        let contract: ColdWireMessage
        switch raw.contract {
        case .transfer(let owner, let to, let amount):
            guard let value = amount.uint64, value > 0 else { throw ColdOrderError.unsupported(Chain.tron.id) }
            // O que a espera mostra e o que vai no contrato: o valor, o destino, e nenhuma taxa (o TRX nao leva).
            guard display.amount == amount, display.destination == to.base58, display.fee == nil else { throw ColdOrderError.displayMismatch }
            contract = ColdWireMessage(.tronTransferContract) { w in
                w.bytes(1, owner.bytes)
                w.bytes(2, to.bytes)
                w.uint(3, value)
            }
        case .triggerSmartContract(let owner, let address, let callValue, let data):
            guard !data.isEmpty, let value = callValue.uint64 else { throw ColdOrderError.unsupported(Chain.tron.id) }
            // Token: quem recebe e quanto saem da chamada `transfer`, e a taxa maxima e o `fee_limit` do pedido.
            guard let transfer = TRC20.decodeTransfer(data), display.amount == transfer.amount, display.destination == transfer.to.base58,
                  display.fee == raw.feeLimit
            else { throw ColdOrderError.displayMismatch }
            contract = ColdWireMessage(.tronTriggerSmartContract) { w in
                w.bytes(1, owner.bytes)
                w.bytes(2, address.bytes)
                w.uint(3, value == 0 ? nil : value)
                w.bytes(4, data)
            }
        }
        // O resultado e um TronSignature com 65 bytes (r, s e v).
        return ColdOrder(kind: .signTransaction, family: .tron, chainID: Chain.tron.id, opening: ColdOrderMessage(opening),
                         answers: [ColdOrderAnswer(key: .sequence(0), message: ColdOrderMessage(contract))],
                         display: display, expectedResult: ColdOrderExpectedResult(signatures: 1, bytes: 66...68))
    }
}

public enum ColdXRPOrder {
    /// A taxa que o aparelho aceita: de 10 drops (`apps/ripple/helpers.py`) ao teto do plano (`XRPLPlanner.maxFeeDrops`,
    /// 1.000 drops), o mesmo que a Cold 2.13.1.8 passou a recusar acima (`escalibur_forma.ripple_payment`, 11/12/2026). Antes
    /// ia ate 1 XRP, o limite da base da Trezor, que o plano nunca alcanca.
    static let feeRange: ClosedRange<UInt64> = 10...1_000
    static let maximumDrops: UInt64 = 100_000_000_000_000_000
    /// As marcas que a OfferCreate pode levar no aparelho: tfPassive, tfImmediateOrCancel, tfFillOrKill e tfSell
    /// (formato-xrp-stellar.md). O tfFullyCanonicalSig o aparelho liga sozinho.
    static let offerFlags: UInt32 = XRPLTransactionFlags.passive | XRPLTransactionFlags.immediateOrCancel
        | XRPLTransactionFlags.fillOrKill | XRPLTransactionFlags.sell
    /// 27/11/2026 00:00 UTC na epoca do XRP Ledger: uma Expiration antes disso o aparelho recusa como vencida.
    static let earliestExpiration: UInt32 = 849_052_800

    /// O pedido de uma transacao do XRP Ledger: so a abertura `RippleSignTx` (tabela vazia). O aparelho serializa ele mesmo,
    /// na ordem canonica, TransactionType, Flags, Sequence, Expiration, OfferSequence, DestinationTag, LastLedgerSequence,
    /// LimitAmount, Amount, TakerPays, TakerGets, Fee, SigningPubKey, Account e Destination, e nada mais: memo, SourceTag,
    /// NetworkID, TicketSequence, SendMax e pagamento parcial nao cabem no aparelho.
    ///
    /// Quatro tipos, exatamente um por pedido: o pagamento em XRP (campo 6), a OfferCreate (10), a OfferCancel (11) e a
    /// TrustSet (12). A linha de confianca antes de uma oferta e outra transacao, e outro pedido.
    public static func build(_ tx: XRPLTransaction, display: ColdOrderDisplay) throws -> ColdOrder {
        let unsupported = ColdOrderError.unsupported(Chain.xrpl.id)
        guard tx.memos.isEmpty, tx.sourceTag == nil, tx.networkID <= XRPLTransaction.networkIDThreshold,
              tx.flags & XRPLTransactionFlags.fullyCanonicalSig != 0, tx.lastLedgerSequence > 0, tx.sequence > 0,
              let fee = tx.fee.uint64, feeRange.contains(fee)
        else { throw unsupported }
        let owner = tx.signer.address
        let marks = tx.flags & ~XRPLTransactionFlags.fullyCanonicalSig
        let body: (field: UInt32, bytes: [UInt8])
        switch tx.body {
        case .payment(let payment):
            guard case .xrp(let drops) = payment.amount, payment.sendMax == nil, payment.deliverMin == nil, !payment.partialPayment,
                  marks == 0, let amount = drops.uint64, amount > 0, amount <= maximumDrops,
                  XRPLAddress.accountID(payment.destination) != nil, payment.destination.hasPrefix("r")
            else { throw unsupported }
            guard display.amount == drops, display.destination == payment.destination, display.fee == tx.fee else {
                throw ColdOrderError.displayMismatch
            }
            var p = ProtoWriter()
            p.uint(1, amount)
            p.string(2, payment.destination)
            p.uint(3, payment.destinationTag.map(UInt64.init))
            body = (6, p.bytes)
        case .offerCreate(let offer):
            // So as marcas da oferta, e nunca tudo ou nada junto com executar o que der.
            let conflicting = XRPLTransactionFlags.immediateOrCancel | XRPLTransactionFlags.fillOrKill
            guard marks & ~offerFlags == 0, marks & conflicting != conflicting,
                  !(offer.takerGets.isXRP && offer.takerPays.isXRP), !Self.sameAsset(offer.takerGets, offer.takerPays)
            else { throw unsupported }
            if let expiration = offer.expiration { guard expiration >= earliestExpiration else { throw unsupported } }
            let gets = try amount(offer.takerGets, owner: owner)
            let pays = try amount(offer.takerPays, owner: owner)
            // O que a espera mostra: o que a oferta entrega (em XRP, os drops exatos), a propria conta e a taxa.
            var shown = display.destination == owner && display.fee == tx.fee
            if case .xrp(let drops) = offer.takerGets { shown = shown && display.amount == drops }
            guard shown else { throw ColdOrderError.displayMismatch }
            var o = ProtoWriter()
            o.bytes(1, gets)
            o.bytes(2, pays)
            o.uint(3, offer.expiration.map(UInt64.init))
            body = (10, o.bytes)
        case .offerCancel(let cancel):
            guard marks == 0, cancel.offerSequence > 0, cancel.offerSequence < tx.sequence else { throw unsupported }
            guard display.amount == 0, display.destination == owner, display.fee == tx.fee else { throw ColdOrderError.displayMismatch }
            var c = ProtoWriter()
            c.uint(1, UInt64(cancel.offerSequence))
            body = (11, c.bytes)
        case .trustSet(let trust):
            // A linha sempre com tfSetNoRipple, e so ela (o planejador grava assim).
            guard marks == XRPLTransactionFlags.setNoRipple else { throw unsupported }
            let limit = try issued(trust.limit, owner: owner, allowZero: true)
            guard display.amount == 0, display.destination == owner, display.fee == tx.fee else { throw ColdOrderError.displayMismatch }
            var t = ProtoWriter()
            t.bytes(1, limit)
            body = (12, t.bytes)
        }
        let opening = ColdWireMessage(.rippleSignTx) { w in
            w.repeatedUInt32(1, tx.signer.path.components)
            w.uint(2, fee)
            w.uint(3, UInt64(tx.flags))
            w.uint(4, UInt64(tx.sequence))
            w.uint(5, UInt64(tx.lastLedgerSequence))
            if body.field == 6 { w.bytes(6, body.bytes) }
            w.bool(7, false)
            if body.field != 6 { w.bytes(body.field, body.bytes) }
        }
        // O resultado e um RippleSignedTx: a assinatura DER (ate 72 B) e a transacao serializada (uns 160 a 270 B).
        return ColdOrder(kind: .signTransaction, family: .xrp, chainID: Chain.xrpl.id, opening: ColdOrderMessage(opening), answers: [],
                         display: display, expectedResult: ColdOrderExpectedResult(signatures: 1, bytes: 150...420))
    }

    /// O mesmo ativo dos dois lados: os dois XRP, ou a mesma moeda do mesmo emissor.
    static func sameAsset(_ a: XRPLAmount, _ b: XRPLAmount) -> Bool {
        switch (a, b) {
        case (.xrp, .xrp): return true
        case (.issued(let x), .issued(let y)): return x.currency == y.currency && x.issuer == y.issuer
        default: return false
        }
    }

    /// `RippleAmount`: drops (1 a 10^17) ou o valor emitido, exatamente um.
    static func amount(_ amount: XRPLAmount, owner: String) throws -> [UInt8] {
        var w = ProtoWriter()
        switch amount {
        case .xrp(let drops):
            guard let value = drops.uint64, value > 0, value <= maximumDrops else { throw ColdOrderError.unsupported(Chain.xrpl.id) }
            w.uint(1, value)
        case .issued(let issued):
            w.bytes(2, try self.issued(issued, owner: owner, allowZero: false))
        }
        return w.bytes
    }

    /// `RippleIssuedAmount`: a moeda (3 caracteres do conjunto ISO do rippled, ou 40 hex de 160 bits), o emissor (endereco
    /// classico, nunca a propria conta) e o valor em texto decimal que o aparelho le de volta ao mesmo numero. "XRP" em
    /// qualquer caixa, o codigo todo zero e o hex que comeca com 00 fora do formato padrao: recusa.
    static func issued(_ amount: XRPLIssuedAmount, owner: String, allowZero: Bool) throws -> [UInt8] {
        let unsupported = ColdOrderError.unsupported(Chain.xrpl.id)
        let currency = amount.currency
        guard !amount.value.isNegative, allowZero || !amount.value.isZero, currency.bytes.count == 20,
              currency.bytes.contains(where: { $0 != 0 })
        else { throw unsupported }
        if let iso = currency.isoCode {
            guard iso.uppercased() != "XRP" else { throw unsupported }
        } else {
            guard currency.bytes[0] != 0 else { throw unsupported }
        }
        let issuer = amount.issuerAddress
        guard issuer.hasPrefix("r"), XRPLAddress.accountID(issuer) == amount.issuer, issuer != owner else { throw unsupported }
        var w = ProtoWriter()
        w.string(1, currency.code)
        w.string(2, issuer)
        w.string(3, valueText(amount.value))
        return w.bytes
    }

    /// O valor como o JSON do rippled escreve: decimal simples ("10.1", "0.00012"), ou mantissa e expoente ("1e-90") quando
    /// o decimal ficaria longo. Os algarismos sao os do numero gravado (no maximo 16), sem arredondar.
    static func valueText(_ value: XRPLDecimal) -> String {
        guard !value.isZero else { return "0" }
        let plain = value.decimalString
        guard plain.count > 32 else { return plain }
        var mantissa = value.mantissa
        var exponent = value.exponent
        while mantissa % 10 == 0 {
            mantissa /= 10
            exponent += 1
        }
        return String(mantissa) + "e" + String(exponent)
    }
}

public enum ColdStellarOrder {
    /// As formas que o aparelho aceita na familia 07 (formato-xrp-stellar.md, fechado pelo firmware em 27/11/2026). Qualquer
    /// outra combinacao de operacoes o aparelho recusa, e o app recusa antes do toque.
    enum Form: Equatable {
        /// Um `StellarPaymentOp` ou um `StellarCreateAccountOp`.
        case send
        /// Ordem limite: `ManageSellOffer` (offer_id 0, amount > 0), sozinha ou depois de um `ChangeTrust` no ativo comprado.
        case limitOrder
        /// Cancelar: `ManageSellOffer` com amount 0 e offer_id > 0.
        case cancelOrder
        /// Confiar no ativo: um `ChangeTrust` num ativo emitido (limit 0 remove a linha).
        case trust
        /// Troca imediata: `PathPaymentStrictSend` para a propria conta, sozinho ou depois de um `ChangeTrust` no ativo
        /// recebido (a forma que a carteira quente monta).
        case swap
    }

    /// A forma da transacao, ou nil quando ela nao cabe em nenhuma. Operacao com conta de origem propria nunca cabe.
    static func form(_ operations: [StellarOperation], owner: StellarAccountID) -> Form? {
        guard operations.allSatisfy({ $0.source == nil }) else { return nil }
        // A troca entrega na propria conta (conta G, sem id de muxed), por ate 5 ativos intermediarios.
        func received(_ body: StellarOperation.Body) -> StellarAsset? {
            guard case .pathPaymentStrictSend(let sendAsset, let sendAmount, let destination, let destAsset, let destMin, let path) = body,
                  sendAsset != destAsset, sendAmount > 0, destMin > 0, !destination.isMuxed, destination.account == owner,
                  path.count <= 5
            else { return nil }
            return destAsset
        }
        func offer(_ body: StellarOperation.Body) -> (buying: StellarAsset, amount: Int64, offerID: Int64)? {
            // O preco vai em uint32 no fio e em int32 no XDR: positivo cabe nos dois (<= 2^31-1).
            guard case .manageSellOffer(let selling, let buying, let amount, let price, let offerID) = body,
                  selling != buying, price.n > 0, price.d > 0, amount >= 0, offerID >= 0
            else { return nil }
            return (buying, amount, offerID)
        }
        switch operations.map(\.body) {
        case let bodies where bodies.count == 1:
            switch bodies[0] {
            case .payment, .createAccount: return .send
            case .changeTrust(let asset, let limit): return !asset.isNative && limit >= 0 ? .trust : nil
            case .pathPaymentStrictSend: return received(bodies[0]) != nil ? .swap : nil
            default:
                guard let sell = offer(bodies[0]) else { return nil }
                if sell.amount > 0, sell.offerID == 0 { return .limitOrder }
                if sell.amount == 0, sell.offerID > 0 { return .cancelOrder }
                return nil
            }
        case let bodies where bodies.count == 2:
            // A linha de confianca tem de ser exatamente do ativo que a oferta compra (ou que a troca recebe), com limite positivo.
            guard case .changeTrust(let trusted, let limit) = bodies[0], !trusted.isNative, limit > 0 else { return nil }
            if let asset = received(bodies[1]) { return asset == trusted ? .swap : nil }
            guard let sell = offer(bodies[1]), sell.buying == trusted, sell.amount > 0, sell.offerID == 0 else { return nil }
            return .limitOrder
        default:
            return nil
        }
    }

    /// O pedido de uma transacao na Stellar: a abertura `StellarSignTx` com os campos da transacao e uma leitura da
    /// sequencia por operacao. So o que a base serializa igual ao app: conta de origem e destino sem id de muxed, prazo
    /// (`timeBounds`) que cabe em 32 bits, operacoes sem conta de origem propria, e so as formas de `Form`: o envio
    /// (`StellarPaymentOp`, `StellarCreateAccountOp`), a ordem limite (`StellarManageSellOfferOp`, com ou sem o
    /// `StellarChangeTrustOp` antes), o cancelamento, o confiar no ativo e a troca imediata (`StellarPathPaymentStrictSendOp`
    /// para a propria conta, com ou sem o `StellarChangeTrustOp` antes).
    public static func build(_ transaction: StellarTransaction, display: ColdOrderDisplay) throws -> ColdOrder {
        let unsupported = ColdOrderError.unsupported(Chain.stellar.id)
        let tx = transaction.tx
        guard !tx.source.isMuxed, tx.source.account == transaction.signer, let bounds = tx.timeBounds,
              let start = UInt32(exactly: bounds.minTime), let end = UInt32(exactly: bounds.maxTime), end > 0,
              tx.sequence > 0, let form = form(tx.operations, owner: transaction.signer)
        else { throw unsupported }
        var memoType: UInt64 = 0
        var memoText: String?
        var memoID: UInt64?
        var memoHash: [UInt8]?
        switch tx.memo {
        case .none: break
        case .text(let bytes):
            // O aparelho escreve o texto em UTF-8: so o texto que volta aos mesmos bytes.
            guard let text = String(bytes: bytes, encoding: .utf8), Array(text.utf8) == bytes, bytes.count <= 28 else { throw unsupported }
            memoType = 1
            memoText = text
        case .id(let id):
            memoType = 2
            memoID = id
        case .hash(let hash):
            guard hash.count == 32 else { throw unsupported }
            memoType = 3
            memoHash = hash
        case .returnHash(let hash):
            guard hash.count == 32 else { throw unsupported }
            memoType = 4
            memoHash = hash
        }
        let opening = ColdWireMessage(.stellarSignTx) { w in
            w.repeatedUInt32(2, transaction.path.components)
            w.string(3, StellarNetwork.passphrase)
            w.string(4, transaction.signer.address)
            w.uint(5, UInt64(tx.fee))
            w.uint(6, UInt64(tx.sequence))
            w.uint(8, UInt64(start))
            w.uint(9, UInt64(end))
            w.uint(10, memoType)
            w.string(11, memoText)
            w.uint(12, memoID)
            w.bytes(13, memoHash)
            w.uint(14, UInt64(tx.operations.count))
        }
        var answers: [ColdOrderAnswer] = []
        for (index, operation) in tx.operations.enumerated() {
            let message: ColdWireMessage
            switch operation.body {
            case .payment(let destination, let asset, let amount):
                guard !destination.isMuxed, amount > 0, let encoded = try? Self.asset(asset) else { throw unsupported }
                message = ColdWireMessage(.stellarPaymentOp) { w in
                    w.string(2, destination.account.address)
                    w.bytes(3, encoded)
                    w.uint(4, Self.zigzag(amount))
                }
            case .createAccount(let destination, let startingBalance):
                guard startingBalance > 0 else { throw unsupported }
                message = ColdWireMessage(.stellarCreateAccountOp) { w in
                    w.string(2, destination.address)
                    w.uint(3, Self.zigzag(startingBalance))
                }
            case .manageSellOffer(let selling, let buying, let amount, let price, let offerID):
                let sold = try Self.asset(selling)
                let bought = try Self.asset(buying)
                message = ColdWireMessage(.stellarManageSellOfferOp) { w in
                    w.bytes(2, sold)
                    w.bytes(3, bought)
                    w.uint(4, Self.zigzag(amount))
                    w.uint(5, UInt64(price.n))
                    w.uint(6, UInt64(price.d))
                    w.uint(7, UInt64(offerID))
                }
            case .changeTrust(let asset, let limit):
                let trusted = try Self.asset(asset)
                message = ColdWireMessage(.stellarChangeTrustOp) { w in
                    w.bytes(2, trusted)
                    w.uint(3, UInt64(limit))
                }
            case .pathPaymentStrictSend(let sendAsset, let sendAmount, let destination, let destAsset, let destMin, let path):
                let sent = try Self.asset(sendAsset)
                let received = try Self.asset(destAsset)
                let hops = try path.map(Self.asset)
                message = ColdWireMessage(.stellarPathPaymentStrictSendOp) { w in
                    w.bytes(2, sent)
                    w.uint(3, Self.zigzag(sendAmount))
                    w.string(4, destination.account.address)
                    w.bytes(5, received)
                    w.uint(6, Self.zigzag(destMin))
                    for hop in hops { w.bytes(7, hop) }
                }
            default:
                // Conta, dados, opcoes: o aparelho nao tem tela para elas.
                throw unsupported
            }
            answers.append(ColdOrderAnswer(key: .sequence(UInt16(index)), message: ColdOrderMessage(message)))
        }
        try checkDisplay(display, form: form, transaction: transaction)
        // O resultado e um StellarSignedTx: a chave publica (32 B) e a assinatura (64 B).
        return ColdOrder(kind: .signTransaction, family: .stellar, chainID: Chain.stellar.id, opening: ColdOrderMessage(opening),
                         answers: answers, display: display, expectedResult: ColdOrderExpectedResult(signatures: 1, bytes: 98...102))
    }

    /// O que a espera mostra tem de ser o que vai nas operacoes. Envio: o destino e o valor da operacao, e a taxa da
    /// transacao. Ordem limite: o que a oferta vende, a propria conta (quem recebe) e a taxa. Cancelar e confiar: nada sai,
    /// a propria conta e a taxa.
    static func checkDisplay(_ display: ColdOrderDisplay, form: Form, transaction: StellarTransaction) throws {
        let tx = transaction.tx
        let fee = BigUInt(UInt64(tx.fee))
        let shown: (destination: String, amount: Int64)
        switch (form, tx.operations.last?.body) {
        case (.send, .payment(let destination, _, let amount)?): shown = (destination.address, amount)
        case (.send, .createAccount(let destination, let balance)?): shown = (destination.address, balance)
        case (.limitOrder, .manageSellOffer(_, _, let amount, _, _)?): shown = (transaction.signer.address, amount)
        case (.swap, .pathPaymentStrictSend(_, let amount, _, _, _, _)?): shown = (transaction.signer.address, amount)
        case (.cancelOrder, _), (.trust, _): shown = (transaction.signer.address, 0)
        default: throw ColdOrderError.displayMismatch
        }
        guard display.destination == shown.destination, display.amount == BigUInt(UInt64(shown.amount)), display.fee == fee else {
            throw ColdOrderError.displayMismatch
        }
    }

    /// `StellarAsset` da base: tipo (0 nativo, 1 ate 4 letras, 2 de 5 a 12), codigo e emissor.
    static func asset(_ asset: StellarAsset) throws -> [UInt8] {
        var w = ProtoWriter()
        guard let issuer = asset.issuer else {
            w.uint(1, 0)
            return w.bytes
        }
        // Codigo de 1 a 4 letras e digitos ASCII (tipo 1) ou de 5 a 12 (tipo 2), e o emissor G inteiro; o resto o aparelho recusa.
        let code = Array(asset.code.utf8)
        let length = code.count
        guard (1...12).contains(length), code.allSatisfy({ (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) }),
              issuer.address.hasPrefix("G")
        else { throw ColdOrderError.unsupported(Chain.stellar.id) }
        w.uint(1, length <= 4 ? 1 : 2)
        w.string(2, asset.code)
        w.string(3, issuer.address)
        return w.bytes
    }

    /// `sint64` do protobuf (zigzag).
    static func zigzag(_ value: Int64) -> UInt64 {
        UInt64(bitPattern: (value << 1) ^ (value >> 63))
    }
}
