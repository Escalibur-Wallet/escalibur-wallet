@testable import EscaliburChains
@testable import EscaliburCold
import EscaliburCore
import Foundation
import Testing

/// O montador do pedido completo e a conferencia do resultado, sem aparelho: os vetores sao as mensagens que o trezorlib
/// do repositorio do firmware mandaria para a mesma transacao (tools/cold/vetores_pedido.py).
@Suite("Carteira fria: pedido completo")
struct ColdOrderTests {
    static let h = DerivationPathHardened.h
    /// A chave privada 1 (a publica e o gerador G): so para assinar nos testes da conferencia.
    static let gerador = [UInt8](hex: "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")!
    static let destino = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4"

    static func chave(_ n: UInt8) -> SecureBytes {
        let key = SecureBytes(capacity: 32)
        key.replaceAll(with: [UInt8](repeating: 0, count: 31) + [n])
        return key
    }

    static func hex(_ text: String) -> [UInt8] { [UInt8](hex: text)! }

    /// A transacao dos vetores: uma entrada (a saida 1 da anterior, 100000 sat), troco 49000 para m/84'/0'/0'/1/0 e
    /// 50000 para o destino.
    static func transacaoBitcoin(anterior: [UInt8] = hex(VetoresPedido.anteriorCrua), valor: UInt64 = 100_000) throws -> UTXOSignableTransaction {
        let troco = try Secp256k1.publicKey(of: chave(2))
        let trocoEndereco = try Address.from(publicKey: troco, chain: .bitcoin)
        let unsigned = UTXOTransaction(
            version: 2,
            inputs: [UTXOTxIn(outpoint: UTXOOutpoint(txid: try #require(UTXOTxID(hex: VetoresPedido.anteriorTxid)), vout: 1), sequence: 0xFFFF_FFFD)],
            outputs: [UTXOTxOut(value: 49_000, scriptPubKey: UTXOScript.p2wpkh(Hash.hash160(troco))),
                      UTXOTxOut(value: 50_000, scriptPubKey: try UTXOScript.scriptPubKey(for: destino, chain: .bitcoin))],
            lockTime: 968_620
        )
        let summary = UTXOSendSummary(
            destination: destino, amount: 50_000, fee: 1_000, feeRate: UTXOFeeRate(satPerVByte: 7), virtualSize: 141,
            change: 49_000, changeAddress: trocoEndereco, absorbedIntoFee: 0, inputCount: 1, sendsAll: false,
            changePath: DerivationPath(components: [h(84), h(0), h(0), 1, 0])
        )
        return try UTXOSignableTransaction(
            chain: .bitcoin, unsigned: unsigned,
            spends: [UTXOSpend(kind: .p2wpkh, path: DerivationPath(components: [h(84), h(0), h(0), 0, 0]), publicKey: gerador, value: valor)],
            summary: summary, previousTransactions: [anterior]
        )
    }

    @Test("Bitcoin: abertura e cada resposta iguais as do trezorlib, com a pergunta certa")
    func bitcoinIgualAoTrezorlib() throws {
        let order = try ColdBitcoinOrder.build(try Self.transacaoBitcoin())
        #expect(order.family == .bitcoin && order.kind == .signTransaction)
        #expect(order.opening.type == 15)
        #expect(Hex.encode(order.opening.payload) == VetoresPedido.signTx)
        let anterior = Self.hex(VetoresPedido.anteriorTxid)
        let esperadas: [(ColdOrderKey, String)] = [
            (.bitcoin(request: .input, txHash: [], index: 0), VetoresPedido.entrada0),
            (.bitcoin(request: .output, txHash: [], index: 0), VetoresPedido.saida0),
            (.bitcoin(request: .output, txHash: [], index: 1), VetoresPedido.saida1),
            (.bitcoin(request: .meta, txHash: anterior, index: 0), VetoresPedido.anteriorMeta),
            (.bitcoin(request: .input, txHash: anterior, index: 0), VetoresPedido.anteriorEntrada0),
            (.bitcoin(request: .output, txHash: anterior, index: 0), VetoresPedido.anteriorSaida0),
            (.bitcoin(request: .output, txHash: anterior, index: 1), VetoresPedido.anteriorSaida1),
        ]
        #expect(order.answers.count == esperadas.count)
        for (chave, vetor) in esperadas {
            let resposta = try #require(order.answer(for: chave), "falta \(chave)")
            #expect(resposta.type == 22)
            #expect(Hex.encode(resposta.payload) == vetor, "\(chave)")
        }
        #expect(order.display == ColdOrderDisplay(amount: 50_000, assetID: "bitcoin", destination: Self.destino, fee: 1_000))
        #expect(order.expectedResult.signatures == 1)
    }

    @Test("Bitcoin: anterior que nao fecha com o outpoint, ou com outro valor, nao vira pedido")
    func bitcoinAnteriorErrada() throws {
        var outra = Self.hex(VetoresPedido.anteriorCrua)
        outra[outra.count - 5] ^= 1
        #expect(throws: ColdOrderError.self) { try ColdBitcoinOrder.build(try Self.transacaoBitcoin(anterior: outra)) }
        #expect(throws: ColdOrderError.self) { try ColdBitcoinOrder.build(try Self.transacaoBitcoin(valor: 100_001)) }
    }

    @Test("EVM: EIP-1559 com dados longos e o pedaco que o aparelho pede; legado sem dados")
    func evmIgualAoTrezorlib() throws {
        let dados = Self.hex(VetoresPedido.evmDados)
        let conta = try EVMAccount(path: DerivationPath(components: [Self.h(44), Self.h(60), Self.h(0), 0, 0]), publicKey: Self.gerador)
        let para = try EVMAddress("0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed")
        let tx = try EVMTransaction(chain: .base, account: conta, nonce: 7, fee: .eip1559(maxPriorityFeePerGas: 100_000_000, maxFeePerGas: 2_000_000_000),
                                    gasLimit: 90_000, to: para, value: BigUInt(1_000_000_000_000_000), data: dados)
        let mostra = ColdOrderDisplay(amount: 1, assetID: "base", destination: para.checksummed, fee: tx.maxExecutionCost)
        let order = try ColdEVMOrder.build(tx, display: mostra)
        #expect(order.opening.type == 452)
        #expect(Hex.encode(order.opening.payload) == VetoresPedido.eip1559)
        var host = ColdOrderHost(order: order)
        let pedido = ColdOrderMessage(ColdWireMessage(.ethereumTxRequest) { $0.uint(1, 476) })
        guard case .reply(let ack) = try host.handle(pedido) else { Issue.record("sem resposta"); return }
        #expect(ack.type == 60 && Hex.encode(ack.payload) == VetoresPedido.eip1559Ack)
        // Mais um pedaco do que os dados tem: o host recusa (pedido incompleto), nao inventa.
        #expect(throws: ColdOrderError.self) { _ = try host.handle(ColdOrderMessage(ColdWireMessage(.ethereumTxRequest) { $0.uint(1, 1) })) }

        let legado = try EVMTransaction(chain: .bnb, account: conta, nonce: 0, fee: .legacy(gasPrice: 3_000_000_000), gasLimit: 21_000,
                                        to: para, value: BigUInt(50_000_000_000_000_000), data: [])
        let pedidoLegado = try ColdEVMOrder.build(legado, display: mostra)
        #expect(pedidoLegado.opening.type == 58)
        #expect(Hex.encode(pedidoLegado.opening.payload) == VetoresPedido.legado)
        #expect(pedidoLegado.answers.isEmpty)
        #expect(order.answers.map(\.key) == [.evmData(offset: 1024, size: 476)])
        // Acima de 6144 bytes de dados o aparelho nao le os dados: o app nem monta.
        let grande = try EVMTransaction(chain: .base, account: conta, nonce: 1, fee: .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 2),
                                        gasLimit: 90_000, to: para, value: 0, data: [UInt8](repeating: 1, count: 6145))
        #expect(throws: ColdOrderError.tooLarge(bytes: 6145)) { try ColdEVMOrder.build(grande, display: mostra) }
    }

    // MARK: Conferencia do resultado

    /// O resultado de um aparelho honesto: a assinatura de cada entrada e a transacao serializada em dois pedacos.
    static func resultadoBitcoin(_ tx: UTXOSignableTransaction, chave: SecureBytes, serializada: [UInt8]? = nil) throws -> [ColdOrderMessage] {
        let der = try Secp256k1.signDER(digest: tx.signingRequests[0].payload, privateKey: chave)
        let crua = try serializada ?? tx.assemble(with: [ProducedSignature(bytes: der)]).raw
        let meio = crua.count / 2
        func pedido(_ tipo: UInt64, _ serial: [UInt8]?) -> ColdOrderMessage {
            ColdOrderMessage(ColdWireMessage(.txRequest) { w in
                w.uint(1, tipo)
                if let serial { w.bytes(3, serial) }
            })
        }
        return [
            pedido(0, nested { $0.uint(1, 0); $0.bytes(2, der); $0.bytes(3, Array(crua[..<meio])) }),
            pedido(3, nested { $0.bytes(3, Array(crua[meio...])) }),
        ]
    }

    @Test("Bitcoin: so transmite a transacao do app, com a assinatura conferida; outra transacao ou outra chave, nada sai")
    func conferenciaBitcoin() throws {
        let tx = try Self.transacaoBitcoin()
        let order = try ColdBitcoinOrder.build(tx)
        // O host junta como resultado so as mensagens com assinatura ou pedaco serializado.
        var host = ColdOrderHost(order: order)
        let honesto = try Self.resultadoBitcoin(tx, chave: Self.chave(1))
        for m in honesto { _ = try? host.handle(m) }
        #expect(host.result == honesto)

        let assinada = try ColdOrderCheck.signedTransaction(tx, order: order, result: honesto)
        #expect(assinada.raw == (try tx.assemble(with: [ProducedSignature(bytes: try Secp256k1.signDER(digest: tx.signingRequests[0].payload, privateKey: Self.chave(1)))])).raw)

        // O aparelho assinou com outra chave (e serializou com ela).
        #expect(throws: ColdOrderError.signatureMismatch) {
            try ColdOrderCheck.signedTransaction(tx, order: order, result: try Self.resultadoBitcoin(tx, chave: Self.chave(3), serializada: assinada.raw))
        }
        // A assinatura confere, mas a transacao serializada pelo aparelho nao e a do app (outra saida).
        var outra = assinada.raw
        outra[outra.count - 20] ^= 0x01
        #expect(throws: ColdOrderError.transactionMismatch) {
            try ColdOrderCheck.signedTransaction(tx, order: order, result: try Self.resultadoBitcoin(tx, chave: Self.chave(1), serializada: outra))
        }
        // Mensagem que nao e de resultado.
        #expect(throws: ColdOrderError.self) {
            try ColdOrderCheck.signedTransaction(tx, order: order, result: honesto + [ColdOrderMessage(type: 2, payload: [])])
        }
        // Sem assinatura (so o pedaco serializado).
        let semAssinatura = [ColdOrderMessage(ColdWireMessage(.txRequest) { w in
            w.uint(1, 3)
            w.bytes(3, nested { $0.bytes(3, assinada.raw) })
        })]
        #expect(throws: ColdOrderError.self) { try ColdOrderCheck.signedTransaction(tx, order: order, result: semAssinatura) }
    }

    @Test("EVM: a chave recuperada da assinatura tem de ser a da conta, sobre o digesto do app")
    func conferenciaEVM() throws {
        let conta = try EVMAccount(path: DerivationPath(components: [Self.h(44), Self.h(60), Self.h(0), 0, 0]), publicKey: Self.gerador)
        let para = try EVMAddress("0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed")
        let tx = try EVMTransaction(chain: .ethereum, account: conta, nonce: 3, fee: .eip1559(maxPriorityFeePerGas: 1_000_000, maxFeePerGas: 30_000_000_000),
                                    gasLimit: 21_000, to: para, value: BigUInt(123_456_789), data: [])
        let order = try ColdEVMOrder.build(tx, display: ColdOrderDisplay(amount: 123_456_789, assetID: "ethereum", destination: para.checksummed, fee: 0))
        func resultado(_ chave: SecureBytes, digesto: [UInt8], v: ((UInt8) -> UInt64)? = nil) throws -> [ColdOrderMessage] {
            let (compacta, id) = try Secp256k1.signRecoverable(digest: digesto, privateKey: chave)
            return [ColdOrderMessage(ColdWireMessage(.ethereumTxRequest) { w in
                w.uint(2, v?(id) ?? UInt64(id))
                w.bytes(3, Array(compacta.prefix(32)))
                w.bytes(4, Array(compacta.suffix(32)))
            })]
        }
        let certo = try resultado(Self.chave(1), digesto: tx.signingDigest)
        let assinada = try ColdOrderCheck.signedTransaction(tx, order: order, result: certo)
        #expect(assinada.raw.first == 0x02)
        #expect(throws: ColdOrderError.signatureMismatch) {
            try ColdOrderCheck.signedTransaction(tx, order: order, result: try resultado(Self.chave(5), digesto: tx.signingDigest))
        }
        // Assinatura valida, mas sobre outra transacao (outro valor): a chave recuperada do digesto do app nao e a da conta.
        let outra = try EVMTransaction(chain: .ethereum, account: conta, nonce: 3, fee: tx.fee, gasLimit: 21_000, to: para, value: BigUInt(999), data: [])
        #expect(throws: ColdOrderError.signatureMismatch) {
            try ColdOrderCheck.signedTransaction(tx, order: order, result: try resultado(Self.chave(1), digesto: outra.signingDigest))
        }
        #expect(throws: ColdOrderError.self) {
            try ColdOrderCheck.signedTransaction(tx, order: order, result: try resultado(Self.chave(1), digesto: tx.signingDigest) { _ in 27 })
        }
        // Legado (EIP-155): v = 35 + 2 x chainId + id.
        #expect(ColdOrderCheck.recoveryID(v: 35 + 2 * 56 + 1, fee: .legacy(gasPrice: 1), chainID: 56) == 1)
        #expect(ColdOrderCheck.recoveryID(v: 27, fee: .legacy(gasPrice: 1), chainID: 56) == nil)
    }

    @Test("Plano: uma ordem por transacao; rede sem montador e recusada antes do toque")
    func planos() throws {
        #expect(ColdOrderBuilder.supports(.bitcoin) && ColdOrderBuilder.supports(.base))
        // Desde 27/11/2026 toda familia do app tem montador (NEAR, Aptos, Sui, TON e Polkadot inclusive).
        #expect(ColdOrderBuilder.supports(.solana) && ColdOrderBuilder.supports(.tron) && ColdOrderBuilder.supports(.polkadot))
        #expect(ColdOrderLimits.deliveryTaps(bytes: 4_000) == 1)
        #expect(ColdOrderLimits.deliveryTaps(bytes: 24 * 1024) == 1)
        #expect(ColdOrderLimits.deliveryTaps(bytes: 30 * 1024) == 2)
        // O pacote do pedido tem o tamanho que a conta de toques usa.
        let order = try ColdBitcoinOrder.build(try Self.transacaoBitcoin())
        #expect(try ColdOrderWire.package(order).count == order.contentBytes)
    }

    @Test("Registro: o tamanho do resultado entra nas conferencias da leitura da volta; o motivo de um codigo que nao abriu tambem")
    func registroDoResultado() throws {
        let c = ColdTapCounters()
        let certo = ColdTapRecord(walletID: nil, startedAt: Date(), duration: 1, purpose: .signScan, step: 2, outcome: .completed,
                                  counters: c, expectedResultBytes: 300...500, resultBytes: 400, context: "Envio de 0,0025 BTC", orderID: "9f3a…c21e")
        #expect(certo.passedAllChecks)
        #expect(certo.checks.map(\.kind) == [.onlyExpectedMessages, .sizesWithinBounds, .resultSizeExpected])
        let fora = ColdTapRecord(walletID: nil, startedAt: Date(), duration: 1, purpose: .signScan, step: 2, outcome: .completed,
                                 counters: c, expectedResultBytes: 300...350, resultBytes: 400)
        #expect(!fora.passedAllChecks)
        // Pela camera nada vem do canal: uma mensagem do aparelho numa leitura e fora do esperado.
        var veio = ColdTapCounters()
        veio.messagesFromDevice = [ColdTapMessage(name: "escaliburPedidoEstado", bytes: 40)]
        #expect(!ColdTapRecord(walletID: nil, startedAt: Date(), duration: 1, purpose: .signScan, step: 2, outcome: .completed, counters: veio).passedAllChecks)
        let motivo = ColdTapRecord(walletID: nil, startedAt: Date(), duration: 1, purpose: .signScan, step: 2, outcome: .failed, counters: c,
                                   returnNotes: ["aead", "conflito"]).addingResultCheck(expected: 1...2, actual: 1)
        #expect(motivo.returnNotes == ["aead", "conflito"])
        let lido = try JSONDecoder().decode(ColdTapRecord.self, from: try JSONEncoder().encode(motivo))
        #expect(lido == motivo)
        // Registro gravado antes deste lote (sem contexto) continua legivel.
        let antigo = try? JSONDecoder().decode(ColdTapRecord.self, from: Data(#"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","startedAt":0,"duration":1,"purpose":"pairing","step":1,"outcome":"completed","counters":{"apdus":0,"apduBytesToDevice":0,"apduBytesFromDevice":0,"packetsToDevice":0,"packetsFromDevice":0,"messagesToDevice":[],"messagesFromDevice":[]},"checks":[]}"#.utf8))
        #expect(antigo != nil && antigo?.context == nil)
    }

    // MARK: PEDIDO-FORMATO (vetores da secao 9)

    static let vetores: [(nome: String, pedidoID: String, pacote: String)] = [
        ("btc_segwit", VetoresFormato.btc_segwit.pedidoID, VetoresFormato.btc_segwit.pacote),
        ("btc_taproot", VetoresFormato.btc_taproot.pedidoID, VetoresFormato.btc_taproot.pacote),
        ("eth", VetoresFormato.eth.pedidoID, VetoresFormato.eth.pacote),
        ("erc20", VetoresFormato.erc20.pedidoID, VetoresFormato.erc20.pacote),
        ("eip712", VetoresFormato.eip712.pedidoID, VetoresFormato.eip712.pacote),
    ]

    @Test("Formato: cada vetor lido e montado de novo da os mesmos bytes e o mesmo pedido_id (cabecalho, ordem das chaves, hash)")
    func formatoIdaEVolta() throws {
        for vetor in Self.vetores {
            let pacote = Self.hex(vetor.pacote)
            let lido = try ColdOrderWire.read(pacote)
            let montado = try ColdOrderWire.package(kind: lido.kind, family: lido.family, opening: lido.opening,
                                                   answers: lido.answers.reversed())
            #expect(montado == pacote, "\(vetor.nome)")
            #expect(Hex.encode(ColdOrderWire.orderID(montado)) == vetor.pedidoID, "\(vetor.nome)")
        }
        // Um byte trocado: o hash nao fecha e o pacote nao e lido.
        var torto = Self.hex(VetoresFormato.eth.pacote)
        torto[40] ^= 1
        #expect(throws: ColdOrderError.self) { try ColdOrderWire.read(torto) }
    }

    @Test("Formato: o montador do app da, byte a byte, os pacotes eth, erc20 e btc_segwit do PEDIDO-FORMATO")
    func formatoPeloMontador() throws {
        let h = Self.h
        let mostra = ColdOrderDisplay(amount: 0, assetID: "ethereum", destination: "", fee: 0)
        let eth = try ColdEVMOrder.build(path: [h(44), h(60), h(0), 0, 100], nonce: 0, fee: .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 0x14),
                                         gasLimit: 0x14, to: "0x1d1c328764a41bda0492b66baa30c4a339ff85ef", value: 0xA, data: [], chainID: 1,
                                         chain: "ethereum", display: mostra)
        #expect(Hex.encode(try ColdOrderWire.package(eth)) == VetoresFormato.eth.pacote)
        let erc20 = try ColdEVMOrder.build(
            path: [h(44), h(60), h(0), 0, 1], nonce: 0, fee: .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 0x14), gasLimit: 0x14,
            to: "0xfc6b5d6af8a13258f7cbd0d39e11b35e01a32f93", value: 0,
            data: Self.hex("a9059cbb000000000000000000000000574bbb36871ba6b78e27f4b4dcfb76ea0091880b0000000000000000000000000000000000000000000000000000000000000123"),
            chainID: 1, chain: "ethereum", display: mostra)
        #expect(Hex.encode(try ColdOrderWire.package(erc20)) == VetoresFormato.erc20.pacote)

        let anterior = try UTXOTransaction(parsing: Self.hex(VetoresPedido.formatoAnterior))
        #expect(anterior.txid.hex == "b36780ceb86807ca6e7535a6fd418b1b788cb9b227d2c8a26a0de295e523219e")
        let btc = try ColdBitcoinOrder.build(
            coinName: "Testnet", chainID: "bitcoin", version: 1, lockTime: 0,
            inputs: [.init(txid: anterior.txid, vout: 0, sequence: 0xFFFF_FFFF, path: [h(84), h(1), h(0), 0, 87], script: .spendWitness, amount: 100_000)],
            outputs: [.address("2N4Q5FhU2497BryFfUgbqkAJE87aKHUhXMp", amount: 40_000), .address("tb1qe48wz5ysk9mlzhkswcxct9tdjw6ejr2l9e6j8q", amount: 50_000)],
            previous: [anterior.txid: anterior], display: ColdOrderDisplay(amount: 40_000, assetID: "bitcoin", destination: "", fee: 0))
        let pacote = try ColdOrderWire.package(btc)
        #expect(Hex.encode(pacote) == VetoresFormato.btc_segwit.pacote)
        #expect(Hex.encode(ColdOrderWire.orderID(pacote)) == VetoresFormato.btc_segwit.pedidoID)
    }

    @Test("Resposta guardada: so vale com o SHA-256 certo e o pedido_id deste pedido; recusa e erro trazem um Failure")
    func respostaGuardada() throws {
        let id = [UInt8](repeating: 0xAB, count: 32)
        let mensagem = ColdOrderMessage(ColdWireMessage(.txRequest) { $0.uint(1, 3) })
        let certa = ColdOrderWire.storedResult(.signed, orderID: id, messages: [mensagem])
        let lida = try ColdOrderWire.parseResult(certa, orderID: id)
        #expect(lida.situation == .signed && lida.messages == [mensagem])
        #expect(throws: ColdOrderError.self) { try ColdOrderWire.parseResult(certa, orderID: [UInt8](repeating: 0xAC, count: 32)) }
        var torta = certa
        torta[45] ^= 1
        #expect(throws: ColdOrderError.self) { try ColdOrderWire.parseResult(torta, orderID: id) }
        let recusa = ColdOrderWire.storedResult(.declined, orderID: id, messages: [ColdOrderMessage(ColdWireMessage(.failure) { $0.uint(1, 4) })])
        #expect(try ColdOrderWire.parseResult(recusa, orderID: id).situation == .declined)
        let recusaSemFailure = ColdOrderWire.storedResult(.declined, orderID: id, messages: [mensagem])
        #expect(throws: ColdOrderError.self) { try ColdOrderWire.parseResult(recusaSemFailure, orderID: id) }
    }

    @Test("Mensagens novas (PEDIDO-FORMATO 6): numeros, campos e leitura do estado; 20002 e 20003 sairam")
    func mensagensNovas() throws {
        let id = [UInt8](repeating: 0x11, count: 32)
        let entregar = ColdOrderWire.deliver(orderID: id, total: 721, offset: 0, data: [1, 2, 3])
        #expect(entregar.type == 20000)
        #expect(Hex.encode(entregar.payload) == "0a20" + String(repeating: "11", count: 32) + "10d10518002203010203")
        #expect(ColdOrderWire.cancel(orderID: id).type == 20004)
        #expect(ColdMessageType(rawValue: 20002) == nil && ColdMessageType(rawValue: 20003) == nil)

        var w = ProtoWriter()
        w.bytes(1, id); w.uint(2, 1); w.uint(3, 8000)
        let estado = try ColdOrderWire.State(try ProtoReader(w.bytes), orderID: id)
        #expect(estado.situation == .receiving && estado.received == 8000)
        #expect(ColdDevice.delivery(estado) == .missing(received: 8000))
        var v = ProtoWriter()
        v.bytes(1, id); v.uint(2, 5); v.uint(4, 4)
        #expect(ColdDevice.delivery(try ColdOrderWire.State(try ProtoReader(v.bytes), orderID: id)) == .invalid(.withPassphrase))
        // Estado de outro pedido e recusado.
        #expect(throws: ColdOrderError.self) { try ColdOrderWire.State(try ProtoReader(w.bytes), orderID: [UInt8](repeating: 0x22, count: 32)) }
    }

    @Test("Solana: o pacote do app igual ao da referencia do formato, e a assinatura conferida contra a mensagem e a chave")
    func solana() throws {
        let de = try SolanaPublicKey(base58: "14CCvQzQzHCVgZM3j9soPnXuJXh1RmCfwLVUcdfbZVBS")
        let mensagem = try SolanaMessage.compileLegacy(
            payer: de, instructions: [SolanaSystemInstruction.transfer(from: de, to: try SolanaPublicKey(bytes: [UInt8](repeating: 0x22, count: 32)),
                                                                      lamports: 10_000_000)],
            recentBlockhash: try SolanaBlockhash(bytes: [UInt8](repeating: 0x33, count: 32)))
        #expect(Hex.encode(mensagem.serialize()) == VetoresPedido.solanaMensagem)
        let tx = try SolanaTransaction(message: mensagem, signerPath: DefaultPaths.path(for: .solana), signer: de, lastValidBlockHeight: 1)
        let pedido = try ColdSolanaOrder.build(tx, display: ColdOrderDisplay(amount: 10_000_000, assetID: "solana", destination: "", fee: 0))
        #expect(Hex.encode(try ColdOrderWire.package(pedido)) == VetoresPedido.solanaPacote)
        #expect(pedido.answers.isEmpty && pedido.family.code == 0x04)
        // Uma assinatura que nao e desta mensagem com esta chave: nada sai.
        let falsa = ColdOrderMessage(ColdWireMessage(.solanaTxSignature) { $0.bytes(1, [UInt8](repeating: 7, count: 64)) })
        #expect(throws: ColdOrderError.signatureMismatch) { try ColdOrderCheck.signedTransaction(tx, order: pedido, result: [falsa]) }
        #expect(throws: ColdOrderError.self) { try ColdOrderCheck.signedTransaction(tx, order: pedido, result: [falsa, falsa]) }
    }
}
