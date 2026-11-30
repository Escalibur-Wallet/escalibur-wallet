@testable import EscaliburChains
@testable import EscaliburCold
import EscaliburCore
import Foundation
import Testing

/// A ordem limite da Escalibur Cold na Stellar (formato-xrp-stellar.md, fechado pelo firmware em 27/11/2026), sem aparelho:
/// o plano e o mesmo que a carteira quente monta, o pedido da familia 07 leva so as formas que o aparelho aceita, e a base de
/// assinatura que o aparelho remonta a partir dos campos e, byte a byte, a do app. A volta so passa com a assinatura da chave
/// guardada da conta sobre o hash que o APP calculou.
@Suite("Carteira fria: ordem limite na Stellar")
struct ColdStellarTradeTests {
    static func chave(_ n: UInt8) -> SecureBytes { ColdOrderTests.chave(n) }

    // MARK: Stellar

    static let usdc = try! StellarAsset(code: "USDC", issuer: "GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN")
    /// Um ativo de codigo longo (alphanum12, tipo 2 no fio).
    static let longo = try! StellarAsset(code: "ABCDEFGHIJKL", issuer: "GB3FQB7JYQ37PVYL3DE7ZWYMQCDXZFQBLA23HHJOYA3MIOHCSLT3BCYY")

    static func stellarContext(seed: SecureBytes = chave(9), trustlines: [StellarTrustline]? = nil) throws -> StellarPlanContext {
        let key = try Ed25519.publicKey(of: seed)
        let source = try StellarSource(path: DefaultPaths.path(for: .stellar), publicKey: key)
        let lines = trustlines ?? [StellarTrustline(asset: usdc, balance: 500_000_000, limit: BigUInt(UInt64(Int64.max)))]
        let account = StellarAccountState(account: source.account, sequence: 4_000_000_000_000, balance: 10_000_000_000, subentryCount: 1,
                                          trustlines: lines)
        return StellarPlanContext(
            walletID: UUID(), source: source, account: account,
            network: StellarNetworkState(baseReserve: 5_000_000, baseFee: 100, feeChargedP90: 100),
            allowedAssets: [usdc, longo], now: Date(), window: .coldDevice
        )
    }

    /// A base de assinatura como o firmware a escreve a partir da abertura e das operacoes (`apps/stellar/sign_tx.py` e
    /// `operations/serialize.py`): o hash da passphrase da rede, ENVELOPE_TYPE_TX, a conta, a taxa, a sequencia, o prazo em
    /// 64 bits, o memo, as operacoes e o ext 0. Escrita aqui do zero, sem o codificador XDR do app.
    static func baseComoOAparelho(_ order: ColdOrder) throws -> [UInt8] {
        var w: [UInt8] = []
        func u32(_ v: UInt64) { w += UInt32(truncatingIfNeeded: v).bigEndianByteArray }
        func u64(_ v: UInt64) { w += v.bigEndianByteArray }
        func conta(_ endereco: String) throws {
            u32(0)
            w += try #require(StellarAccountID(address: endereco)).publicKey
        }
        func ativo(_ bytes: [UInt8]) throws {
            let a = try ProtoReader(bytes)
            let tipo = try a.required(1, a.uint)
            u32(tipo)
            guard tipo != 0 else { return }
            let codigo = Array(try #require(try a.string(2)).utf8)
            let largura = tipo == 1 ? 4 : 12
            #expect(codigo.count <= largura)
            w += codigo + [UInt8](repeating: 0, count: largura - codigo.count)
            try conta(try #require(try a.string(3)))
        }
        func zigzag(_ v: UInt64) -> UInt64 { UInt64(bitPattern: Int64(bitPattern: v >> 1) ^ -Int64(bitPattern: v & 1)) }

        let o = try ProtoReader(order.opening.payload)
        w += Hash.sha256(Array(try #require(try o.string(3)).utf8))
        u32(2)
        try conta(try #require(try o.string(4)))
        u32(try o.required(5, o.uint))
        u64(try o.required(6, o.uint))
        u32(1)
        u64(try o.required(8, o.uint))
        u64(try o.required(9, o.uint))
        let memo = try o.required(10, o.uint)
        u32(memo)
        #expect(memo == 0, "as ordens vao sem memo")
        let total = try o.required(14, o.uint)
        u32(total)
        #expect(Int(total) == order.answers.count)
        for (indice, resposta) in order.answers.enumerated() {
            #expect(resposta.key == .sequence(UInt16(indice)))
            let op = try ProtoReader(resposta.message.payload)
            #expect(try op.string(1) == nil, "operacao sem conta de origem")
            u32(0)
            switch resposta.message.type {
            case ColdMessageType.stellarManageSellOfferOp.rawValue:
                u32(3)
                try ativo(try #require(try op.bytes(2)))
                try ativo(try #require(try op.bytes(3)))
                u64(zigzag(try op.required(4, op.uint)))
                u32(try op.required(5, op.uint))
                u32(try op.required(6, op.uint))
                u64(try op.required(7, op.uint))
            case ColdMessageType.stellarChangeTrustOp.rawValue:
                u32(6)
                try ativo(try #require(try op.bytes(2)))
                u64(try op.required(3, op.uint))
            case ColdMessageType.stellarPathPaymentStrictSendOp.rawValue:
                u32(13)
                try ativo(try #require(try op.bytes(2)))
                u64(zigzag(try op.required(3, op.uint)))
                try conta(try #require(try op.string(4)))
                try ativo(try #require(try op.bytes(5)))
                u64(zigzag(try op.required(6, op.uint)))
                let rota = try op.repeatedBytes(7)
                u32(UInt64(rota.count))
                for salto in rota { try ativo(salto) }
            default:
                Issue.record("operacao \(resposta.message.type)")
            }
        }
        u32(0)
        return w
    }

    static func stellarTx(_ plan: SigningPlan) throws -> StellarTransaction {
        #expect(plan.transactions.count == 1)
        return try #require(plan.transactions.first as? StellarTransaction)
    }

    static func stellarResposta(_ key: [UInt8], _ signature: [UInt8]) -> ColdOrderMessage {
        ColdOrderMessage(ColdWireMessage(.stellarSignedTx) { $0.bytes(1, key); $0.bytes(2, signature) })
    }

    /// O pedido da fria para o plano que a quente monta, e a mesma transacao byte a byte; a volta so passa com a chave da conta.
    static func confereStellar(_ plan: SigningPlan, seed: SecureBytes = chave(9), wallet: ColdOrder.Wallet = .standard) throws -> ColdOrder {
        let tx = try Self.stellarTx(plan)
        let orders = try ColdOrderBuilder.build(plan, wallet: wallet)
        #expect(orders.count == 1)
        let order = try #require(orders.first)
        #expect(order.family.code == 0x07 && order.kind == .signTransaction && order.opening.type == 202 && order.wallet == wallet)
        #expect(try Self.baseComoOAparelho(order) == tx.tx.signaturePayload(networkID: StellarNetwork.networkID))
        #expect(Hash.sha256(try Self.baseComoOAparelho(order)) == tx.hash)
        // O pacote sai e volta igual, e o host local responde cada operacao na ordem.
        let lido = try ColdOrderWire.read(try ColdOrderWire.package(order))
        #expect(lido.family == 0x07 && lido.answers.count == order.answers.count)
        var host = ColdOrderHost(order: order)
        for resposta in order.answers {
            #expect(try host.handle(ColdOrderMessage(type: ColdMessageType.stellarTxOpRequest.rawValue, payload: [])) == .reply(resposta.message))
        }

        let assinada = try ColdOrderCheck.signedTransaction(tx, order: order, result: [Self.stellarResposta(tx.signer.publicKey, try Ed25519.sign(tx.hash, seed: seed))])
        #expect(assinada.id == Hex.encode(tx.hash))
        // Outra chave, ou a assinatura de outra transacao: o alarme, e nada sai.
        #expect(throws: ColdOrderError.signatureMismatch) {
            try ColdOrderCheck.signedTransaction(tx, order: order, result: [Self.stellarResposta(tx.signer.publicKey, try Ed25519.sign(tx.hash, seed: chave(8)))])
        }
        #expect(throws: ColdOrderError.signatureMismatch) {
            try ColdOrderCheck.signedTransaction(tx, order: order, result: [Self.stellarResposta(tx.signer.publicKey, try Ed25519.sign(Hash.sha256([1, 2, 3]), seed: seed))])
        }
        #expect(throws: ColdOrderError.signatureMismatch) {
            try ColdOrderCheck.signedTransaction(tx, order: order, result: [Self.stellarResposta(try Ed25519.publicKey(of: chave(8)), try Ed25519.sign(tx.hash, seed: seed))])
        }
        return order
    }

    @Test("Stellar: a ordem limite da quente (so a oferta) vai igual pela fria, com 10 minutos de prazo e a carteira da passphrase")
    func stellarOrdemLimite() throws {
        let context = try Self.stellarContext()
        let plan = try StellarPlanner.planLimitOrder(sell: .native, amount: 1_000_000_000, buy: Self.usdc, minimumReceive: 2_500_000_000,
                                                     context: context)
        #expect(plan.review.kind == .limitOrder)
        let order = try Self.confereStellar(plan, wallet: .passphrase)
        #expect(order.answers.map(\.message.type) == [ColdMessageType.stellarManageSellOfferOp.rawValue])
        let tx = try Self.stellarTx(plan)
        #expect(tx.tx.timeBounds?.maxTime == UInt64(context.now.timeIntervalSince1970) + UInt64(SigningWindow.coldSeconds))
        // A espera mostra o que a oferta vende, a propria conta e a taxa.
        #expect(order.display.amount == 1_000_000_000 && order.display.destination == tx.signer.address && order.display.fee == BigUInt(UInt64(tx.tx.fee)))
        let oferta = try ProtoReader(order.answers[0].message.payload)
        #expect(try oferta.uint(4) == 2_000_000_000 && oferta.uint(7) == 0) // sint64 em zigzag; offer_id 0
        #expect(try ProtoReader(try #require(try oferta.bytes(3))).uint(1) == 1)
    }

    @Test("Stellar: a ordem que abre a linha de confianca antes (ChangeTrust + ManageSellOffer) vai igual, com o ativo de 12 letras")
    func stellarComLinha() throws {
        let plan = try StellarPlanner.planLimitOrder(sell: .native, amount: 1_000_000_000, buy: Self.longo, minimumReceive: 300_000_000,
                                                     context: try Self.stellarContext())
        let order = try Self.confereStellar(plan)
        #expect(order.answers.map(\.message.type) == [ColdMessageType.stellarChangeTrustOp.rawValue, ColdMessageType.stellarManageSellOfferOp.rawValue])
        let linha = try ProtoReader(order.answers[0].message.payload)
        #expect(try linha.uint(3) == UInt64(Int64.max))
        #expect(try ProtoReader(try #require(try linha.bytes(2))).uint(1) == 2)
    }

    @Test("Stellar: cancelar e confiar no ativo vao iguais pela fria; a espera nao mostra valor saindo")
    func stellarCancelarEConfiar() throws {
        let cancel = try StellarPlanner.planCancelOrder(offerID: 123_456_789, selling: Self.usdc, buying: .native, context: try Self.stellarContext())
        let pedido = try Self.confereStellar(cancel)
        let oferta = try ProtoReader(pedido.answers[0].message.payload)
        #expect(try oferta.uint(4) == 0 && oferta.uint(5) == 1 && oferta.uint(6) == 1 && oferta.uint(7) == 123_456_789)
        #expect(pedido.display.amount == 0)

        let trust = try StellarPlanner.planAddTrustline(Self.longo, context: try Self.stellarContext())
        #expect(trust.review.kind == .trustline)
        let linha = try Self.confereStellar(trust)
        #expect(linha.answers.map(\.message.type) == [ColdMessageType.stellarChangeTrustOp.rawValue] && linha.display.amount == 0)
    }

    static func stellarFeita(_ bodies: [StellarOperation.Body], sources: [StellarMuxedAccount?]? = nil) throws -> StellarTransaction {
        let context = try Self.stellarContext()
        let operations = bodies.enumerated().map { StellarOperation($1, source: sources?[$0]) }
        let tx = try StellarTx(source: StellarMuxedAccount(account: context.source.account), fee: 100 * UInt32(bodies.count),
                               sequence: 4_000_000_000_001, timeBounds: StellarTimeBounds(minTime: 0, maxTime: UInt64(Date().timeIntervalSince1970) + 600),
                               memo: .none, operations: operations)
        return StellarTransaction(tx: tx, path: context.source.path, signer: context.source.account)
    }

    @Test("Stellar: formas fora do que o aparelho aceita sao recusadas antes do toque")
    func stellarFormasRecusadas() throws {
        let preco = StellarPrice(n: 5, d: 2)
        let oferta = StellarOperation.Body.manageSellOffer(selling: .native, buying: Self.usdc, amount: 10_000_000, price: preco, offerID: 0)
        let linha = StellarOperation.Body.changeTrust(asset: Self.usdc, limit: Int64.max)
        func display(_ tx: StellarTransaction, _ amount: BigUInt) -> ColdOrderDisplay {
            ColdOrderDisplay(amount: amount, assetID: "stellar", destination: tx.signer.address, fee: BigUInt(UInt64(tx.tx.fee)))
        }
        // As que passam, para comparar.
        for bodies in [[oferta], [linha, oferta]] {
            let tx = try Self.stellarFeita(bodies)
            #expect(try ColdStellarOrder.build(tx, display: display(tx, 10_000_000)).answers.count == bodies.count)
        }
        let outra = try StellarAsset(code: "EURC", issuer: "GB3FQB7JYQ37PVYL3DE7ZWYMQCDXZFQBLA23HHJOYA3MIOHCSLT3BCYY")
        let recusadas: [(String, [StellarOperation.Body])] = [
            ("mudar uma oferta aberta (offer_id e valor)", [.manageSellOffer(selling: .native, buying: Self.usdc, amount: 10_000_000, price: preco, offerID: 77)]),
            ("cancelar sem offer_id", [.manageSellOffer(selling: Self.usdc, buying: .native, amount: 0, price: StellarPrice(n: 1, d: 1), offerID: 0)]),
            ("linha de outro ativo antes da oferta", [.changeTrust(asset: outra, limit: Int64.max), oferta]),
            ("linha com limite zero antes da oferta", [.changeTrust(asset: Self.usdc, limit: 0), oferta]),
            ("oferta antes da linha", [oferta, linha]),
            ("duas ofertas", [oferta, oferta]),
            ("tres operacoes", [linha, oferta, oferta]),
            ("troca para outra conta", [.pathPaymentStrictSend(sendAsset: .native, sendAmount: 1, destination: StellarMuxedAccount(account: Self.usdc.issuer!),
                                                              destAsset: Self.usdc, destMin: 1, path: [])]),
            ("troca para a propria conta com id de muxed", [.pathPaymentStrictSend(sendAsset: .native, sendAmount: 1,
                                                                                   destination: StellarMuxedAccount(account: try Self.stellarContext().source.account, id: 7),
                                                                                   destAsset: Self.usdc, destMin: 1, path: [])]),
            ("linha de outro ativo antes da troca", [.changeTrust(asset: outra, limit: Int64.max),
                                                    .pathPaymentStrictSend(sendAsset: .native, sendAmount: 1, destination: StellarMuxedAccount(account: try Self.stellarContext().source.account),
                                                                           destAsset: Self.usdc, destMin: 1, path: [])]),
        ]
        for (caso, bodies) in recusadas {
            let tx = try Self.stellarFeita(bodies)
            #expect(throws: ColdOrderError.unsupported("stellar"), "\(caso)") { try ColdStellarOrder.build(tx, display: display(tx, 0)) }
        }
        // Vender e comprar o mesmo ativo, linha no XLM e limite negativo: o XDR do app ja nao monta (`StellarOperation.validate`).
        // Operacao com conta de origem propria, mesmo a da carteira.
        let propria = try Self.stellarFeita([oferta], sources: [StellarMuxedAccount(account: try Self.stellarContext().source.account)])
        #expect(throws: ColdOrderError.unsupported("stellar")) { try ColdStellarOrder.build(propria, display: display(propria, 10_000_000)) }
        // A espera com outro valor, outro destino ou outra taxa: nada e entregue.
        let tx = try Self.stellarFeita([oferta])
        for errado in [display(tx, 9_999_999), ColdOrderDisplay(amount: 10_000_000, assetID: "stellar", destination: Self.usdc.issuer!.address, fee: 100),
                       ColdOrderDisplay(amount: 10_000_000, assetID: "stellar", destination: tx.signer.address, fee: 101)] {
            #expect(throws: ColdOrderError.displayMismatch) { try ColdStellarOrder.build(tx, display: errado) }
        }
    }

    @Test("Stellar: a troca imediata da quente (path payment para a propria conta, com rota) vai igual pela fria")
    func stellarTroca() throws {
        let troca = try StellarPlanner.planSwap(send: .native, amount: 100_000_000, receive: Self.usdc, quotedReceive: 20_000_000,
                                                slippageBasisPoints: 50, path: [Self.longo], context: try Self.stellarContext())
        #expect(troca.review.kind == .swap)
        let pedido = try Self.confereStellar(troca)
        #expect(pedido.answers.map(\.message.type) == [ColdMessageType.stellarPathPaymentStrictSendOp.rawValue])
        let op = try ProtoReader(pedido.answers[0].message.payload)
        #expect(try op.uint(3) == 200_000_000 && op.uint(6) == 2 * 19_900_000 && op.string(4) == (try Self.stellarTx(troca)).signer.address)
        #expect(try op.repeatedBytes(7).count == 1)
        #expect(pedido.display.amount == 100_000_000)
        // Sem a linha do ativo recebido: ChangeTrust e path payment na mesma transacao, um pedido so.
        let semLinha = try StellarPlanner.planSwap(send: .native, amount: 100_000_000, receive: Self.longo, quotedReceive: 20_000_000,
                                                   slippageBasisPoints: 50, context: try Self.stellarContext())
        let comLinha = try Self.confereStellar(semLinha)
        #expect(comLinha.answers.map(\.message.type) == [ColdMessageType.stellarChangeTrustOp.rawValue, ColdMessageType.stellarPathPaymentStrictSendOp.rawValue])
    }

    @Test("Stellar: ordem vencida com a assinatura certa e 'o prazo venceu', nunca o alarme")
    func stellarOrdemVencida() throws {
        let preco = StellarPrice(n: 5, d: 2)
        let context = try Self.stellarContext()
        let tx = try StellarTx(source: StellarMuxedAccount(account: context.source.account), fee: 100, sequence: 4_000_000_000_001,
                               timeBounds: StellarTimeBounds(minTime: 0, maxTime: UInt64(Date().timeIntervalSince1970) - 10), memo: .none,
                               operations: [StellarOperation(.manageSellOffer(selling: .native, buying: Self.usdc, amount: 10_000_000, price: preco, offerID: 0))])
        let transaction = StellarTransaction(tx: tx, path: context.source.path, signer: context.source.account)
        let pedido = try ColdStellarOrder.build(transaction, display: ColdOrderDisplay(amount: 10_000_000, assetID: "stellar",
                                                                                       destination: transaction.signer.address, fee: 100))
        #expect(throws: ColdOrderError.expired) {
            try ColdOrderCheck.signedTransaction(transaction, order: pedido,
                                                 result: [Self.stellarResposta(transaction.signer.publicKey, try Ed25519.sign(transaction.hash, seed: Self.chave(9)))])
        }
    }
}

extension ProtoReader {
    /// Os bytes de um campo repetido (a rota do path payment), na ordem.
    func repeatedBytes(_ field: UInt32) throws -> [[UInt8]] {
        try (fields[field] ?? []).map { value in
            guard case .bytes(let bytes) = value else { throw Failure.malformed }
            return bytes
        }
    }
}
