@testable import EscaliburChains
@testable import EscaliburCold
import EscaliburCore
import Foundation
import Testing

/// Tron, XRP Ledger e Stellar pela fria, sem aparelho: o montador manda so os campos que a base serializa igual ao app, e
/// a conferencia do toque 2 so aceita a assinatura da chave guardada sobre o digesto que o APP calculou. A prova contra o
/// codigo de assinatura da base e o emulador (ColdOrderEmulatorTests, ColdNFCEmulatorTests).
@Suite("Carteira fria: Tron, XRP e Stellar")
struct ColdLedgerOrderTests {
    static let h = DerivationPathHardened.h
    static let xrpDisplay = ColdOrderDisplay(amount: 100_000_000, assetID: "xrpl", destination: "rBKz5MC2iXdoS3XgnNSYmF69K1Yo4NS3Ws", fee: 12)

    /// O que a espera mostra num envio Stellar: o destino e o valor da operacao, e a taxa.
    static func xlmDisplay(_ tx: StellarTransaction) -> ColdOrderDisplay {
        switch tx.tx.operations[0].body {
        case .payment(let d, _, let a): return ColdOrderDisplay(amount: BigUInt(UInt64(a)), assetID: "stellar", destination: d.address, fee: 100)
        case .createAccount(let d, let a): return ColdOrderDisplay(amount: BigUInt(UInt64(a)), assetID: "stellar", destination: d.address, fee: 100)
        default: return ColdOrderDisplay(amount: 0, assetID: "stellar", destination: "", fee: 100)
        }
    }

    static func chave(_ n: UInt8) -> SecureBytes { ColdOrderTests.chave(n) }

    // MARK: Tron

    static func tron(_ contract: (TronAddress) throws -> TronContract, memo: [UInt8] = [], feeLimit: BigUInt = 0) throws -> TronTransaction {
        let key = try Secp256k1.publicKey(of: chave(1))
        let owner = try TronAddress(publicKey: key)
        let raw = try TronRawTransaction(
            refBlockBytes: [0x12, 0x34], refBlockHash: [1, 2, 3, 4, 5, 6, 7, 8], expiration: 1_764_000_600_000, memo: memo,
            contract: try contract(owner), timestamp: 1_764_000_000_000, feeLimit: feeLimit
        )
        return try TronTransaction(raw: raw, path: DefaultPaths.path(for: .tron), publicKey: key)
    }

    /// O raw como o firmware monta a partir da abertura e do contrato (`apps/tron/sign_tx.py`): `TronRawTransaction` em
    /// proto2, os obrigatorios sempre, os opcionais so quando vieram.
    static func rawComoOAparelho(_ order: ColdOrder) throws -> [UInt8] {
        let o = try ProtoReader(order.opening.payload)
        let contrato = try #require(order.answers.first?.message)
        let tipo: UInt64 = contrato.type == ColdMessageType.tronTransferContract.rawValue ? 1 : 31
        let nome = tipo == 1 ? "TransferContract" : "TriggerSmartContract"
        var parametro = ProtoWriter()
        parametro.string(1, "type.googleapis.com/protocol." + nome)
        parametro.bytes(2, contrato.payload)
        var bruto = ProtoWriter()
        bruto.uint(1, tipo)
        bruto.bytes(2, parametro.bytes)
        var w = ProtoWriter()
        w.bytes(1, try o.required(2, o.bytes))
        w.bytes(4, try o.required(3, o.bytes))
        w.uint(8, try o.required(4, o.uint))
        w.bytes(10, try o.bytes(5))
        w.bytes(11, bruto.bytes)
        w.uint(14, try o.required(6, o.uint))
        w.uint(18, try o.uint(7))
        return w.bytes
    }

    /// O que o aparelho devolveria: r, s e v = 27 + id.
    static func assinaturaTron(_ tx: TronTransaction, chave n: UInt8 = 1) throws -> ColdOrderMessage {
        let (c, id) = try Secp256k1.signRecoverable(digest: tx.txID, privateKey: chave(n))
        return ColdOrderMessage(ColdWireMessage(.tronSignature) { $0.bytes(1, c + [27 + id]) })
    }

    @Test("Tron: TRX e TRC-20 com o raw que o aparelho remonta igual ao do app; a assinatura de outra chave nao sai")
    func tronPedido() throws {
        let destino = try #require(TronAddress(base58: "TJRabPrwbZy45sbavfcjinPJC18kjpRTv8"))
        let trx = try Self.tron { .transfer(owner: $0, to: destino, amount: 1_500_000) }
        let mostra = ColdOrderDisplay(amount: 1_500_000, assetID: "tron", destination: destino.base58, fee: nil)
        let pedido = try ColdTronOrder.build(trx, display: mostra)
        // A espera tem de mostrar o que vai no contrato: outro valor, outro destino ou uma taxa que nao vai, nada e entregue.
        for errado in [ColdOrderDisplay(amount: 1_400_000, assetID: "tron", destination: destino.base58, fee: nil),
                       ColdOrderDisplay(amount: 1_500_000, assetID: "tron", destination: "TLsV52sRDL79HXGGm9yzwKibb6BeruhUzy", fee: nil),
                       ColdOrderDisplay(amount: 1_500_000, assetID: "tron", destination: destino.base58, fee: 1)] {
            #expect(throws: ColdOrderError.displayMismatch) { try ColdTronOrder.build(trx, display: errado) }
        }
        #expect(pedido.family.code == 0x05 && pedido.answers.count == 1 && pedido.answers[0].key.bytes == [0xFF, 0xFF, 0, 0])
        #expect(try Self.rawComoOAparelho(pedido) == trx.raw.serialized())
        let pacote = try ColdOrderWire.package(pedido)
        let lido = try ColdOrderWire.read(pacote)
        #expect(lido.family == 0x05 && lido.opening.type == 2202 && lido.answers.first?.1.type == 2205)

        let assinada = try ColdOrderCheck.signedTransaction(trx, order: pedido, result: [try Self.assinaturaTron(trx)])
        #expect(assinada.id == Hex.encode(trx.txID))
        #expect(throws: ColdOrderError.signatureMismatch) {
            try ColdOrderCheck.signedTransaction(trx, order: pedido, result: [try Self.assinaturaTron(trx, chave: 2)])
        }
        // v fora de 27 a 30, tamanho errado ou outra mensagem: recusa.
        let ruim = ColdOrderMessage(ColdWireMessage(.tronSignature) { $0.bytes(1, [UInt8](repeating: 1, count: 64) + [5]) })
        #expect(throws: ColdOrderError.self) { try ColdOrderCheck.signedTransaction(trx, order: pedido, result: [ruim]) }

        // Token (USDT), com memo e fee_limit: os dois vao e o raw continua igual.
        let usdt = try Self.tron({ .triggerSmartContract(owner: $0, contract: TRC20.usdt.contract, callValue: 0,
                                                         data: try TRC20.transferCalldata(to: destino, amount: 2_000_000)) },
                                 memo: Array("pedido 7".utf8), feeLimit: 30_000_000)
        let pedidoToken = try ColdTronOrder.build(usdt, display: ColdOrderDisplay(amount: 2_000_000, assetID: "usdt", destination: destino.base58,
                                                                                   fee: 30_000_000))
        #expect(try Self.rawComoOAparelho(pedidoToken) == usdt.raw.serialized())
        #expect(try ColdOrderCheck.signedTransaction(usdt, order: pedidoToken, result: [try Self.assinaturaTron(usdt)]).raw.count > 100)

        // O host local do app responde o contrato a primeira leitura, e a assinatura fecha o fluxo.
        var host = ColdOrderHost(order: pedido)
        #expect(try host.handle(ColdOrderMessage(type: ColdMessageType.tronContractRequest.rawValue, payload: [])) == .reply(pedido.answers[0].message))
        #expect(throws: ColdOrderError.self) { try host.handle(ColdOrderMessage(type: ColdMessageType.tronContractRequest.rawValue, payload: [])) }
    }

    // MARK: XRP

    static func xrp(memos: [XRPLMemo] = [], tag: UInt32? = 7, fee: BigUInt = 12) throws -> XRPLTransaction {
        let signer = try XRPLSigner(path: DefaultPaths.path(for: .xrpl), publicKey: try Secp256k1.publicKey(of: chave(1)))
        let payment = try XRPLPayment(destination: "rBKz5MC2iXdoS3XgnNSYmF69K1Yo4NS3Ws", amount: .xrp(drops: 100_000_000), destinationTag: tag)
        return try XRPLTransaction(signer: signer, body: .payment(payment), fee: fee, sequence: 25, lastLedgerSequence: 99_000_150, memos: memos)
    }

    @Test("XRP: pagamento em XRP pela abertura; o aparelho tem de devolver a mesma transacao serializada, com a assinatura da conta")
    func xrpPedido() throws {
        let tx = try Self.xrp()
        let pedido = try ColdXRPOrder.build(tx, display: Self.xrpDisplay)
        #expect(throws: ColdOrderError.displayMismatch) {
            try ColdXRPOrder.build(tx, display: ColdOrderDisplay(amount: 100_000_000, assetID: "xrpl", destination: "rBKz5MC2iXdoS3XgnNSYmF69K1Yo4NS3Ws", fee: 13))
        }
        #expect(pedido.family.code == 0x06 && pedido.answers.isEmpty && pedido.opening.type == 402)
        let o = try ProtoReader(pedido.opening.payload)
        #expect(try o.uint(2) == 12 && o.uint(3) == 0x8000_0000 && o.uint(4) == 25 && o.uint(5) == 99_000_150)
        let pagamento = try ProtoReader(try #require(try o.bytes(6)))
        #expect(try pagamento.uint(1) == 100_000_000 && pagamento.string(2) == "rBKz5MC2iXdoS3XgnNSYmF69K1Yo4NS3Ws" && pagamento.uint(3) == 7)

        let der = try Secp256k1.signDER(digest: tx.signingDigest, privateKey: Self.chave(1))
        let certa = try tx.assemble(with: [ProducedSignature(bytes: der)])
        func resposta(_ assinatura: [UInt8], _ serializada: [UInt8]) -> ColdOrderMessage {
            ColdOrderMessage(ColdWireMessage(.rippleSignedTx) { $0.bytes(1, assinatura); $0.bytes(2, serializada) })
        }
        #expect(try ColdOrderCheck.signedTransaction(tx, order: pedido, result: [resposta(der, certa.raw)]) == certa)
        // A assinatura certa, mas o aparelho serializou outra coisa: nada sai.
        var outra = certa.raw
        outra[outra.count - 1] ^= 1
        #expect(throws: ColdOrderError.transactionMismatch) {
            try ColdOrderCheck.signedTransaction(tx, order: pedido, result: [resposta(der, outra)])
        }
        let deOutraChave = try Secp256k1.signDER(digest: tx.signingDigest, privateKey: Self.chave(2))
        #expect(throws: ColdOrderError.signatureMismatch) {
            try ColdOrderCheck.signedTransaction(tx, order: pedido, result: [resposta(deOutraChave, certa.raw)])
        }

        // O que a base nao serializa igual: memo e taxa fora da faixa do aparelho. Recusa antes do toque.
        #expect(throws: ColdOrderError.unsupported("xrpl")) { try ColdXRPOrder.build(try Self.xrp(memos: [try XRPLMemo.text("oi")]), display: Self.xrpDisplay) }
        #expect(throws: ColdOrderError.unsupported("xrpl")) { try ColdXRPOrder.build(try Self.xrp(fee: 2_000_000), display: Self.xrpDisplay) }
        // Sem tag, o campo nao vai.
        let semTag = try ColdXRPOrder.build(try Self.xrp(tag: nil), display: Self.xrpDisplay)
        #expect(try ProtoReader(try #require(try ProtoReader(semTag.opening.payload).bytes(6))).uint(3) == nil)
    }

    // MARK: Stellar

    static func stellar(_ body: (StellarAccountID) throws -> StellarOperation.Body, memo: StellarMemo = .none,
                        source: StellarMuxedAccount? = nil,
                        maxTime: UInt64 = UInt64(Date.now.timeIntervalSince1970) + 600) throws -> (StellarTransaction, SecureBytes) {
        let seed = chave(9)
        let conta = try StellarAccountID(publicKey: try Ed25519.publicKey(of: seed))
        let destino = try StellarAccountID(publicKey: [UInt8](repeating: 0x44, count: 32))
        let tx = try StellarTx(source: source ?? StellarMuxedAccount(account: conta), fee: 100, sequence: 4_000_000_000_001,
                               timeBounds: StellarTimeBounds(minTime: 0, maxTime: maxTime),
                               memo: memo, operations: [StellarOperation(try body(destino))])
        return (StellarTransaction(tx: tx, path: DefaultPaths.path(for: .stellar), signer: conta), seed)
    }

    @Test("Stellar: abertura e uma operacao por leitura; so a assinatura da conta sobre o hash do app sai")
    func stellarPedido() throws {
        let (tx, seed) = try Self.stellar({ .payment(destination: StellarMuxedAccount(account: $0), asset: .native, amount: 25_000_000) },
                                          memo: .text(Array("oi".utf8)))
        let pedido = try ColdStellarOrder.build(tx, display: Self.xlmDisplay(tx))
        #expect(throws: ColdOrderError.displayMismatch) {
            try ColdStellarOrder.build(tx, display: ColdOrderDisplay(amount: 25_000_001, assetID: "stellar", destination: Self.xlmDisplay(tx).destination, fee: 100))
        }
        #expect(pedido.family.code == 0x07 && pedido.answers.count == 1 && pedido.answers[0].message.type == 211)
        let o = try ProtoReader(pedido.opening.payload)
        #expect(try o.string(3) == StellarNetwork.passphrase && o.string(4) == tx.signer.address && o.uint(5) == 100)
        #expect(try o.uint(6) == 4_000_000_000_001 && o.uint(10) == 1 && o.string(11) == "oi" && o.uint(14) == 1)
        let op = try ProtoReader(pedido.answers[0].message.payload)
        #expect(try op.uint(4) == 50_000_000) // sint64 em zigzag

        let assinatura = try Ed25519.sign(tx.hash, seed: seed)
        func resposta(_ chave: [UInt8], _ assinatura: [UInt8]) -> ColdOrderMessage {
            ColdOrderMessage(ColdWireMessage(.stellarSignedTx) { $0.bytes(1, chave); $0.bytes(2, assinatura) })
        }
        #expect(try ColdOrderCheck.signedTransaction(tx, order: pedido, result: [resposta(tx.signer.publicKey, assinatura)]).id == Hex.encode(tx.hash))
        #expect(throws: ColdOrderError.signatureMismatch) {
            try ColdOrderCheck.signedTransaction(tx, order: pedido, result: [resposta([UInt8](repeating: 1, count: 32), assinatura)])
        }
        let outra = try Ed25519.sign(Hash.sha256(Array("outra".utf8)), seed: seed)
        #expect(throws: ColdOrderError.signatureMismatch) {
            try ColdOrderCheck.signedTransaction(tx, order: pedido, result: [resposta(tx.signer.publicKey, outra)])
        }

        // Conta nova: CreateAccount; ativo emitido com codigo de 4 letras.
        let (nova, _) = try Self.stellar { .createAccount(destination: $0, startingBalance: 10_000_000) }
        #expect(try ColdStellarOrder.build(nova, display: Self.xlmDisplay(nova)).answers[0].message.type == 210)
        let usdc = try StellarAsset(code: "USDC", issuer: "GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN")
        #expect(try ProtoReader(try ColdStellarOrder.asset(usdc)).uint(1) == 1)
        // Destino muxed (o aparelho so escreve conta G): recusa antes do toque.
        let (muxed, _) = try Self.stellar { .payment(destination: StellarMuxedAccount(account: $0, id: 9), asset: .native, amount: 1) }
        #expect(throws: ColdOrderError.unsupported("stellar")) { try ColdStellarOrder.build(muxed, display: Self.xlmDisplay(nova)) }
    }

    @Test("Stellar vencida com a assinatura certa: 'o prazo venceu', nunca o alarme de assinatura que nao confere; com outra assinatura, o alarme")
    func stellarVencida() throws {
        let (tx, seed) = try Self.stellar({ .payment(destination: StellarMuxedAccount(account: $0), asset: .native, amount: 25_000_000) },
                                          maxTime: UInt64(Date.now.timeIntervalSince1970) - 10)
        let pedido = try ColdStellarOrder.build(tx, display: Self.xlmDisplay(tx))
        func resposta(_ assinatura: [UInt8]) -> ColdOrderMessage {
            ColdOrderMessage(ColdWireMessage(.stellarSignedTx) { $0.bytes(1, tx.signer.publicKey); $0.bytes(2, assinatura) })
        }
        #expect(throws: ColdOrderError.expired) {
            try ColdOrderCheck.signedTransaction(tx, order: pedido, result: [resposta(try Ed25519.sign(tx.hash, seed: seed))])
        }
        // A assinatura e conferida antes do prazo: a de outro digesto continua sendo o alarme, vencida ou nao.
        let outra = try Ed25519.sign(Hash.sha256(Array("outra".utf8)), seed: seed)
        #expect(throws: ColdOrderError.signatureMismatch) { try ColdOrderCheck.signedTransaction(tx, order: pedido, result: [resposta(outra)]) }
        // E o plano inteiro pela mesma conferencia (o que o app chama no fim da busca).
        let plano = SigningPlan(walletID: UUID(), chain: .stellar, review: PlanReview(kind: .send, title: "", lines: []), transactions: [tx])
        #expect(throws: ColdOrderError.expired) {
            try ColdOrderCheck.signedTransactions(plan: plano, orders: [pedido], results: [[resposta(try Ed25519.sign(tx.hash, seed: seed))]])
        }
    }

    // MARK: Contas, versao e plano

    @Test("Chave de Tron e XRP vinda do aparelho: so entra a que da o endereco; sem a chave, a conta so recebe")
    func chaveDoEndereco() throws {
        let key = try Secp256k1.publicKey(of: Self.chave(1))
        let outra = try Secp256k1.publicKey(of: Self.chave(2))
        for chain in [Chain.tron, Chain.xrpl] {
            let address = try Address.from(publicKey: key, chain: chain)
            #expect(try ColdDevice.secp256k1Key(key, address: address, chain: chain) == key)
            #expect(try ColdDevice.secp256k1Key(nil, address: address, chain: chain).isEmpty)
            #expect(throws: ColdError.self) { try ColdDevice.secp256k1Key(outra, address: address, chain: chain) }
            #expect(throws: ColdError.self) { try ColdDevice.secp256k1Key(Array(key.dropFirst()), address: address, chain: chain) }
        }
    }

    @Test("Versao da Escalibur (Features campo 200): lida quando vem, nil sem o campo, recusada fora do desenho de versao")
    func versaoEscalibur() throws {
        func features(_ versao: String?) -> [UInt8] {
            var w = ProtoWriter()
            w.string(1, "escaliburwallet.com"); w.uint(2, 2); w.uint(3, 13); w.uint(4, 1)
            w.string(200, versao)
            return w.bytes
        }
        let nova = try ColdFeatures(ProtoReader(features("0.1.0")))
        #expect(nova.escaliburVersion == "0.1.0" && nova.version == (2, 13, 1))
        #expect(try ColdFeatures(ProtoReader(features(nil))).escaliburVersion == nil)
        for ruim in ["", "1", "0.1.0\n", "0.1.0 Escalibur", "<b>1</b>.0", "1..0", String(repeating: "1.", count: 20) + "1"] {
            #expect(throws: (any Error).self, "\(ruim)") { _ = try ColdFeatures(ProtoReader(features(ruim))) }
        }
    }

    @Test("Plano: Tron, XRP, Stellar, a Solana (com o nonce da Escalibur) e as redes novas saem pelo envio da fria")
    func redesDoEnvio() {
        for chain in [Chain.bitcoin, .ethereum, .tron, .xrpl, .stellar, .solana, .near, .aptos, .sui, .ton, .polkadot] {
            #expect(ColdOrderBuilder.sendableFromApp(chain), "\(chain.id)")
        }
        #expect(ColdOrderKey.sequence(258).bytes == [0xFF, 0xFF, 0x01, 0x02])
    }

    @Test("Prazo da fria: Tron 10 min, XRP 150 ledgers, Stellar 10 min; o quente continua curto")
    func prazoDaFria() throws {
        let bloco = try TronBlockReference(number: 5, id: UInt64(5).bigEndianByteArray + [UInt8](repeating: 1, count: 24), timestamp: 1_000)
        #expect(bloco.expiration(now: 1_000) == 61_000)
        #expect(bloco.expiration(now: 1_000, window: .coldDevice) == 601_000)
        #expect(XRPLPlanner.coldLedgerWindow == 150 && XRPLPlanner.ledgerWindow == 20)
    }
}
