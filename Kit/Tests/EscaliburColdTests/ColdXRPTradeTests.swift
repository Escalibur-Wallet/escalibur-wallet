@testable import EscaliburChains
@testable import EscaliburCold
import EscaliburCore
import Foundation
import Testing

/// A ordem limite da Escalibur Cold no XRP Ledger (formato-xrp-stellar.md, fechado pelo firmware em 27/11/2026), sem
/// aparelho: o plano e o mesmo que a carteira quente monta, o `RippleSignTx` leva so os campos das formas que o aparelho
/// aceita (10, 11 e 12), e a transacao que o aparelho serializa a partir deles e, byte a byte, o tx_blob do app. A volta so
/// passa com a assinatura da chave guardada sobre o digesto do APP e com a transacao serializada igual a do app.
@Suite("Carteira fria: ordem limite no XRP Ledger")
struct ColdXRPTradeTests {
    static func chave(_ n: UInt8) -> SecureBytes { ColdOrderTests.chave(n) }

    // MARK: XRP Ledger

    static let bitstamp = "rvYAfWj5gh67oV6fW32ZzP3Aw4Eubs59B"
    static let rlusdIssuer = "rMxCKbEDwqr76QuheSUMdEGf4B9xJ8m5De"
    static let rlusd = try! XRPLCurrency(code: "524C555344000000000000000000000000000000")
    static let ledgerIndex: UInt32 = 100_000_000

    static func signer() throws -> XRPLSigner {
        try XRPLSigner(path: DefaultPaths.path(for: .xrpl), publicKey: try Secp256k1.publicKey(of: chave(1)))
    }

    static func curated() throws -> [XRPLCuratedAsset] {
        [try XRPLCuratedAsset(currency: XRPLCurrency(code: "USD"), issuer: bitstamp, issuerName: "Bitstamp", decimals: 6),
         try XRPLCuratedAsset(currency: rlusd, issuer: rlusdIssuer, issuerName: "Ripple", decimals: 6)]
    }

    static func ledger() -> XRPLLedgerState {
        XRPLLedgerState(validatedLedgerIndex: ledgerIndex, reserveBase: 1_000_000, reserveIncrement: 200_000, openLedgerFee: 10)
    }

    static func account(_ signer: XRPLSigner, sequence: UInt32 = 77, owners: UInt32 = 3) -> XRPLAccountState {
        XRPLAccountState(address: signer.address, sequenceReadings: [sequence, sequence], balance: 250_000_000, ownerCount: owners)
    }

    static func xrpOffer(give: XRPLOfferAsset, receive: XRPLOfferAsset, expiration: Date? = Date().addingTimeInterval(86_400),
                         sequence: UInt32 = 77, requests: Int = 1) throws -> SigningPlan {
        let signer = try Self.signer()
        return try XRPLPlanner.planOffer(
            XRPLOfferIntent(give: give, receiveAtLeast: receive, expiration: expiration, sell: true, timeInForce: .goodTilExpiration),
            signer: signer, account: Self.account(signer, sequence: sequence, owners: requests > 1 ? 4 : 3), ledger: Self.ledger(),
            curated: try Self.curated(), walletID: UUID(), window: .coldDevice, requests: requests
        )
    }

    /// A transacao como o aparelho a serializa a partir do `RippleSignTx` (formato-xrp-stellar.md, ordem canonica:
    /// TransactionType, Flags, Sequence, Expiration, OfferSequence, LastLedgerSequence, LimitAmount, TakerPays, TakerGets,
    /// Fee, SigningPubKey, TxnSignature, Account), escrita aqui campo a campo, sem o codificador do app.
    static func blobComoOAparelho(_ order: ColdOrder, signature: [UInt8], publicKey: [UInt8]) throws -> [UInt8] {
        func issued(_ bytes: [UInt8]) throws -> [UInt8] {
            let r = try ProtoReader(bytes)
            let code = try #require(try r.string(1))
            let currency: [UInt8] = code.utf8.count == 3 ? [UInt8](repeating: 0, count: 12) + Array(code.utf8) + [UInt8](repeating: 0, count: 5)
                : try #require(Hex.decode(code))
            let value = try XRPLDecimal(try #require(try r.string(3)))
            let issuerText = try #require(try r.string(2))
            let issuer = try #require(XRPLAddress.accountID(issuerText))
            return value.serializedValue.bigEndianByteArray + currency + issuer
        }
        func amount(_ bytes: [UInt8]?) throws -> [UInt8] {
            let r = try ProtoReader(try #require(bytes))
            if let drops = try r.uint(1) {
                #expect(try r.bytes(2) == nil)
                return (0x4000_0000_0000_0000 | drops).bigEndianByteArray
            }
            return try issued(try #require(try r.bytes(2)))
        }
        let o = try ProtoReader(order.opening.payload)
        #expect(try o.bytes(6) == nil && o.bool(7) == false)
        var type: UInt16 = 0
        var expiration: UInt32?
        var offerSequence: UInt32?
        var limit: [UInt8]?
        var pays: [UInt8]?
        var gets: [UInt8]?
        var kinds = 0
        if let offer = try o.bytes(10) {
            kinds += 1
            type = 7
            let r = try ProtoReader(offer)
            gets = try amount(try r.bytes(1))
            pays = try amount(try r.bytes(2))
            expiration = try r.uint32(3)
        }
        if let cancel = try o.bytes(11) {
            kinds += 1
            type = 8
            offerSequence = try ProtoReader(cancel).uint32(1)
        }
        if let trust = try o.bytes(12) {
            kinds += 1
            type = 20
            limit = try issued(try #require(try ProtoReader(trust).bytes(1)))
        }
        #expect(kinds == 1, "exatamente um tipo de transacao")
        let account = try #require(XRPLAddress.accountID(try Address.from(publicKey: publicKey, chain: .xrpl)))
        var w: [UInt8] = [0x12] + type.bigEndianByteArray
        w += [0x22] + (UInt32(try o.required(3, o.uint)) | 0x8000_0000).bigEndianByteArray
        w += [0x24] + UInt32(try o.required(4, o.uint)).bigEndianByteArray
        if let expiration { w += [0x2A] + expiration.bigEndianByteArray }
        if let offerSequence { w += [0x20, 0x19] + offerSequence.bigEndianByteArray }
        w += [0x20, 0x1B] + UInt32(try o.required(5, o.uint)).bigEndianByteArray
        if let limit { w += [0x63] + limit }
        if let pays { w += [0x64] + pays }
        if let gets { w += [0x65] + gets }
        w += [0x68] + (0x4000_0000_0000_0000 | (try o.required(2, o.uint))).bigEndianByteArray
        w += [0x73, UInt8(publicKey.count)] + publicKey
        w += [0x74, UInt8(signature.count)] + signature
        w += [0x81, 20] + account
        return w
    }

    static func xrpResposta(_ assinatura: [UInt8], _ serializada: [UInt8]) -> ColdOrderMessage {
        ColdOrderMessage(ColdWireMessage(.rippleSignedTx) { $0.bytes(1, assinatura); $0.bytes(2, serializada) })
    }

    /// Cada transacao do plano: o aparelho remonta a mesma, byte a byte, e a volta so passa com a assinatura da conta e com
    /// a transacao serializada igual a do app. Devolve os pedidos e o resultado de cada um.
    @discardableResult
    static func confereXRP(_ plan: SigningPlan, wallet: ColdOrder.Wallet = .standard) throws -> ([ColdOrder], [[ColdOrderMessage]]) {
        let orders = try ColdOrderBuilder.build(plan, wallet: wallet)
        #expect(orders.count == plan.transactions.count)
        var results: [[ColdOrderMessage]] = []
        for (transaction, order) in zip(plan.transactions, orders) {
            let tx = try #require(transaction as? XRPLTransaction)
            #expect(order.family.code == 0x06 && order.opening.type == 402 && order.answers.isEmpty && order.wallet == wallet)
            let der = try Secp256k1.signDER(digest: tx.signingDigest, privateKey: Self.chave(1))
            let certa = try tx.assemble(with: [ProducedSignature(bytes: der)])
            #expect(try Self.blobComoOAparelho(order, signature: der, publicKey: tx.signer.publicKey) == certa.raw)
            let resposta = Self.xrpResposta(der, certa.raw)
            #expect(try ColdOrderCheck.signedTransaction(tx, order: order, result: [resposta]) == certa)
            // A assinatura certa, mas o aparelho serializou outra coisa: nada sai.
            var outra = certa.raw
            outra[outra.count / 2] ^= 1
            #expect(throws: ColdOrderError.transactionMismatch) {
                try ColdOrderCheck.signedTransaction(tx, order: order, result: [Self.xrpResposta(der, outra)])
            }
            // Outra chave, ou a assinatura de outra transacao: o alarme.
            let deOutraChave = try Secp256k1.signDER(digest: tx.signingDigest, privateKey: Self.chave(2))
            #expect(throws: ColdOrderError.signatureMismatch) {
                try ColdOrderCheck.signedTransaction(tx, order: order, result: [Self.xrpResposta(deOutraChave, certa.raw)])
            }
            let deOutraTransacao = try Secp256k1.signDER(digest: Hash.sha512Half([1, 2, 3]), privateKey: Self.chave(1))
            #expect(throws: ColdOrderError.signatureMismatch) {
                try ColdOrderCheck.signedTransaction(tx, order: order, result: [Self.xrpResposta(deOutraTransacao, certa.raw)])
            }
            #expect(order.expectedResult.bytes.contains(resposta.payload.count))
            results.append([resposta])
        }
        // O plano inteiro pela mesma conferencia, na ordem.
        #expect(try ColdOrderCheck.signedTransactions(plan: plan, orders: orders, results: results).count == orders.count)
        return (orders, results)
    }

    @Test("XRP: a ordem limite da quente (XRP por RLUSD, tfSell, com Expiration) vai igual pela fria, com 150 ledgers")
    func xrpOrdemLimite() throws {
        let plan = try Self.xrpOffer(give: .xrp(drops: 5_000_000), receive: .issued(currency: Self.rlusd, issuer: Self.rlusdIssuer, value: "8.123456"))
        let (orders, _) = try Self.confereXRP(plan, wallet: .passphrase)
        let tx = try #require(plan.transactions.first as? XRPLTransaction)
        #expect(tx.lastLedgerSequence == Self.ledgerIndex + XRPLPlanner.coldLedgerWindow)
        let o = try ProtoReader(orders[0].opening.payload)
        #expect(try o.uint(3) == 0x8008_0000 && o.uint(5) == UInt64(Self.ledgerIndex + 150) && o.bytes(11) == nil && o.bytes(12) == nil)
        let oferta = try ProtoReader(try #require(try o.bytes(10)))
        #expect(try ProtoReader(try #require(try oferta.bytes(1))).uint(1) == 5_000_000)
        let pagaBytes = try #require(try oferta.bytes(2))
        let recebeBytes = try #require(try ProtoReader(pagaBytes).bytes(2))
        let recebe = try ProtoReader(recebeBytes)
        #expect(try recebe.string(1) == "524C555344000000000000000000000000000000" && recebe.string(2) == Self.rlusdIssuer && recebe.string(3) == "8.123456")
        guard case .offerCreate(let criada) = tx.body else { Issue.record("esperava OfferCreate"); return }
        let gravada = try oferta.uint32(3)
        #expect(criada.expiration != nil && gravada == criada.expiration)
        #expect(orders[0].display.amount == 5_000_000 && orders[0].display.destination == tx.signer.address && orders[0].display.fee == tx.fee)

        // Vender o token por XRP, sem prazo: a oferta vai sem Expiration.
        let venda = try Self.xrpOffer(give: .issued(currency: XRPLCurrency(code: "USD"), issuer: Self.bitstamp, value: "12.5"), receive: .xrp(drops: 9_000_000),
                                      expiration: nil)
        let (pedidos, _) = try Self.confereXRP(venda)
        #expect(try ProtoReader(try #require(try ProtoReader(pedidos[0].opening.payload).bytes(10))).uint(3) == nil)
    }

    @Test("XRP: TrustSet e OfferCreate em dois pedidos, Sequences seguidas, 300 ledgers nas duas, nada antes das duas assinaturas")
    func xrpLinhaEOferta() throws {
        let signer = try Self.signer()
        let trust = try XRPLPlanner.planTrustline(
            XRPLTrustlineIntent(currency: Self.rlusd, issuer: Self.rlusdIssuer, limit: "1000000000000"), signer: signer,
            account: Self.account(signer), ledger: Self.ledger(), curated: try Self.curated(), walletID: UUID(), window: .coldDevice, requests: 2
        )
        let offer = try XRPLPlanner.planOffer(
            XRPLOfferIntent(give: .xrp(drops: 5_000_000), receiveAtLeast: .issued(currency: Self.rlusd, issuer: Self.rlusdIssuer, value: "8"),
                            expiration: nil, sell: true),
            signer: signer, account: Self.account(signer, sequence: 78, owners: 4), ledger: Self.ledger(), curated: try Self.curated(),
            walletID: trust.walletID, window: .coldDevice, requests: 2
        )
        let plan = try XRPLPlanner.combineTrustlineAndOffer(trust: trust, offer: offer)
        #expect(plan.review.kind == .limitOrder && plan.transactions.count == 2)
        let lasts = plan.transactions.compactMap { ($0 as? XRPLTransaction)?.lastLedgerSequence }
        #expect(lasts == [Self.ledgerIndex + 300, Self.ledgerIndex + 300])
        let (orders, results) = try Self.confereXRP(plan)
        let linha = try ProtoReader(orders[0].opening.payload)
        #expect(try linha.uint(3) == 0x8002_0000 && linha.uint(4) == 77 && linha.bytes(10) == nil)
        let trustBytes = try #require(try linha.bytes(12))
        let limiteBytes = try #require(try ProtoReader(trustBytes).bytes(1))
        let limite = try ProtoReader(limiteBytes)
        #expect(try limite.string(1) == "524C555344000000000000000000000000000000" && limite.string(3) == "1000000000000")
        #expect(orders[0].display.amount == 0 && orders[1].display.amount == 5_000_000)
        #expect(try ProtoReader(orders[1].opening.payload).uint(4) == 78)
        // So a primeira assinatura voltou: o plano nao fecha, e nada sai.
        #expect(throws: ColdOrderError.self) { try ColdOrderCheck.signedTransactions(plan: plan, orders: orders, results: [results[0]]) }
        // As duas trocadas de lugar: a oferta com a assinatura da linha nao confere.
        #expect(throws: ColdOrderError.self) { try ColdOrderCheck.signedTransactions(plan: plan, orders: orders, results: results.reversed()) }
    }

    @Test("XRP: o cancelamento vai igual pela fria, sem valor saindo")
    func xrpCancelar() throws {
        let signer = try Self.signer()
        let plan = try XRPLPlanner.planCancelOffer(XRPLCancelOfferIntent(offerSequence: 70), signer: signer, account: Self.account(signer),
                                                   ledger: Self.ledger(), walletID: UUID(), window: .coldDevice)
        let (orders, _) = try Self.confereXRP(plan)
        let o = try ProtoReader(orders[0].opening.payload)
        #expect(try o.uint(3) == 0x8000_0000 && ProtoReader(try #require(try o.bytes(11))).uint32(1) == 70)
        #expect(orders[0].display.amount == 0)
    }

    static func xrpFeita(_ body: XRPLTransactionBody, fee: BigUInt = 12, sequence: UInt32 = 77, memos: [XRPLMemo] = [],
                         sourceTag: UInt32? = nil) throws -> XRPLTransaction {
        try XRPLTransaction(signer: try Self.signer(), body: body, fee: fee, sequence: sequence, lastLedgerSequence: Self.ledgerIndex + 150,
                            sourceTag: sourceTag, memos: memos)
    }

    @Test("XRP: formas fora do que o aparelho aceita sao recusadas antes do toque")
    func xrpFormasRecusadas() throws {
        let owner = try Self.signer().address
        let usd = try XRPLCurrency(code: "USD")
        func iou(_ value: String, _ currency: XRPLCurrency? = nil, issuer: String? = nil) throws -> XRPLAmount {
            .issued(try XRPLIssuedAmount(value: XRPLDecimal(value), currency: currency ?? usd, issuer: issuer ?? Self.bitstamp))
        }
        func oferta(gets: XRPLAmount, pays: XRPLAmount, expiration: UInt32? = nil) throws -> XRPLTransactionBody {
            .offerCreate(try XRPLOfferCreate(takerGets: gets, takerPays: pays, expiration: expiration, options: [.sell]))
        }
        func mostra(_ tx: XRPLTransaction, _ amount: BigUInt = 1_000_000) -> ColdOrderDisplay {
            ColdOrderDisplay(amount: amount, assetID: "xrpl", destination: owner, fee: tx.fee)
        }
        let boa = try Self.xrpFeita(try oferta(gets: .xrp(drops: 1_000_000), pays: try iou("2")))
        #expect(try ColdXRPOrder.build(boa, display: mostra(boa)).opening.type == 402)

        let recusadas: [(String, XRPLTransaction)] = [
            ("memo", try Self.xrpFeita(try oferta(gets: .xrp(drops: 1_000_000), pays: try iou("2")), memos: [try XRPLMemo.text("oi")])),
            ("SourceTag", try Self.xrpFeita(try oferta(gets: .xrp(drops: 1_000_000), pays: try iou("2")), sourceTag: 9)),
            ("taxa acima de 1 XRP", try Self.xrpFeita(try oferta(gets: .xrp(drops: 1_000_000), pays: try iou("2")), fee: 1_000_001)),
            ("emissor e a propria conta", try Self.xrpFeita(try oferta(gets: .xrp(drops: 1_000_000), pays: try iou("2", issuer: owner)))),
            ("moeda xrp minuscula", try Self.xrpFeita(try oferta(gets: .xrp(drops: 1_000_000), pays: try iou("2", try XRPLCurrency(ledgerCode: "xrp"))))),
            ("hex com 00 fora do padrao", try Self.xrpFeita(try oferta(gets: .xrp(drops: 1_000_000),
                                                                      pays: try iou("2", try XRPLCurrency(ledgerCode: "0000000000000000000000005553440000000001"))))),
            ("Expiration antes de 27/11/2026", try Self.xrpFeita(try oferta(gets: .xrp(drops: 1_000_000), pays: try iou("2"), expiration: 849_052_799))),
            ("OfferCancel de oferta que ainda nao existe", try Self.xrpFeita(.offerCancel(try XRPLOfferCancel(offerSequence: 77)))),
        ]
        for (caso, tx) in recusadas {
            #expect(throws: ColdOrderError.unsupported("xrpl"), "\(caso)") { try ColdXRPOrder.build(tx, display: mostra(tx, 0)) }
        }
        // No limite exato do aparelho: a Expiration de 27/11/2026 00:00 UTC passa.
        let noLimite = try Self.xrpFeita(try oferta(gets: .xrp(drops: 1_000_000), pays: try iou("2"), expiration: 849_052_800))
        #expect(try ColdXRPOrder.build(noLimite, display: mostra(noLimite)).opening.type == 402)

        // A espera com outro valor, outro destino ou outra taxa: nada e entregue.
        for errado in [mostra(boa, 999_999), ColdOrderDisplay(amount: 1_000_000, assetID: "xrpl", destination: Self.bitstamp, fee: boa.fee),
                       ColdOrderDisplay(amount: 1_000_000, assetID: "xrpl", destination: owner, fee: 13)] {
            #expect(throws: ColdOrderError.displayMismatch) { try ColdXRPOrder.build(boa, display: errado) }
        }
    }

    @Test("XRP: a troca imediata da quente (OfferCreate tfSell + tfFillOrKill) vai igual pela fria")
    func xrpTroca() throws {
        let signer = try Self.signer()
        let troca = try XRPLPlanner.planOffer(
            XRPLOfferIntent(give: .xrp(drops: 5_000_000), receiveAtLeast: .issued(currency: try XRPLCurrency(code: "USD"), issuer: Self.bitstamp, value: "8"),
                            expiration: Date().addingTimeInterval(30 * 60), sell: true, timeInForce: .fillOrKill),
            signer: signer, account: Self.account(signer), ledger: Self.ledger(), curated: try Self.curated(), walletID: UUID(), window: .coldDevice
        )
        #expect(troca.review.kind == .swap)
        let (orders, _) = try Self.confereXRP(troca)
        #expect(try ProtoReader(orders[0].opening.payload).uint(3) == 0x800C_0000)
        #expect(orders[0].display.amount == 5_000_000)
    }

    @Test("XRP: o valor do token vai como o texto do JSON do rippled e volta ao mesmo numero, sem arredondar")
    func xrpValorEmTexto() throws {
        for (texto, esperado) in [("10.1", "10.1"), ("0.00012", "0.00012"), ("1e-7", "0.0000001"), ("1000000000000", "1000000000000"),
                                  ("1234567890123456", "1234567890123456"), ("0", "0"), ("1234567890123456e-96", "1234567890123456e-96"),
                                  ("9999999999999999e80", "9999999999999999e80"), ("5e-40", "5e-40")] {
            let valor = try XRPLDecimal(texto)
            let escrito = ColdXRPOrder.valueText(valor)
            #expect(escrito == esperado, "\(texto)")
            #expect(try XRPLDecimal(escrito) == valor, "\(texto)")
        }
    }
}
