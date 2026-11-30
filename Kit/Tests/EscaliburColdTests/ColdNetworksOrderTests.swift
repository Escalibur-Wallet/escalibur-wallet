@testable import EscaliburChains
@testable import EscaliburCold
import EscaliburCore
@testable import EscaliburKeys
import Foundation
import Testing

/// Litecoin, Dogecoin e Cardano pela fria: as contas lidas do aparelho e o pedido de cada rede, conferidos contra o que o
/// trezorlib do repositorio do firmware manda para a mesma transacao (vetores tirados com `trezorlib.messages` e
/// `cardano.sign_tx` sobre uma sessao que so grava, como o `_Gravador` do tools/pedido_lib.py).
@Suite("Carteira fria: Litecoin, Dogecoin e Cardano")
struct ColdNetworksOrderTests {
    static let h = DerivationPathHardened.h
    static func hex(_ text: String) -> [UInt8] { [UInt8](hex: text)! }

    // MARK: Redes do envio

    @Test("O envio pela fria inclui Litecoin, Dogecoin, Cardano, a Solana e as redes novas; o nome da moeda e o do firmware")
    func redesDoEnvio() {
        for chain in [Chain.bitcoin, .litecoin, .dogecoin, .cardano, .ethereum, .tron, .xrpl, .stellar, .solana, .near, .aptos, .sui, .ton, .polkadot] {
            #expect(ColdOrderBuilder.sendableFromApp(chain) && ColdOrderBuilder.supports(chain), "\(chain.id)")
        }
        #expect(ColdBitcoinOrder.coinName(.bitcoin) == "Bitcoin")
        #expect(ColdBitcoinOrder.coinName(.litecoin) == "Litecoin")
        #expect(ColdBitcoinOrder.coinName(.dogecoin) == "Dogecoin")
        #expect(ColdDevice.utxoCoin(.litecoin)?.script == .p2wpkh && ColdDevice.utxoCoin(.dogecoin)?.script == .p2pkh)
        #expect(ColdDevice.readableChains.contains(.litecoin) && ColdDevice.readableChains.contains(.dogecoin))
    }

    // MARK: Contas

    @Test("Contas de Litecoin e Dogecoin a partir da chave estendida do aparelho: o mesmo endereco e a mesma xpub da quente")
    func contasUTXO() throws {
        let quente = try AccountDeriver.derive(try ColdOrderEmulatorTests.segredo(), chains: [.litecoin, .dogecoin]).accounts
        for chain in [Chain.litecoin, .dogecoin] {
            let conta = try #require(quente.first { $0.chainID == chain.id })
            let xpub = try #require(conta.accountXPub)
            let doAparelho = ColdPublicKey(depth: 3, fingerprint: 0, childNumber: Self.h(0), chainCode: xpub.chainCode, publicKey: xpub.publicKey,
                                           xpub: "", rootFingerprint: nil)
            let fria = try ColdDevice.utxoAccount(chain, key: doAparelho)
            #expect(fria == conta, "\(chain.id)")
            // Chave de outro nivel (o aparelho respondeu outro caminho): recusa da leitura.
            let torta = ColdPublicKey(depth: 4, fingerprint: 0, childNumber: 0, chainCode: xpub.chainCode, publicKey: xpub.publicKey,
                                      xpub: "", rootFingerprint: nil)
            #expect(throws: ColdError.self) { try ColdDevice.utxoAccount(chain, key: torta) }
        }
        #expect(quente.first { $0.chainID == "litecoin" }?.address.hasPrefix("ltc1") == true)
        #expect(quente.first { $0.chainID == "dogecoin" }?.address.hasPrefix("D") == true)
    }

    @Test("Os pedidos de chave e endereco de Litecoin e Dogecoin pelo caminho e o script do app")
    func pedidosDeChave() throws {
        let ltc = ColdRequests.getPublicKey(path: [Self.h(84), Self.h(2), Self.h(0)], coinName: "Litecoin", show: false, scriptType: .p2wpkh)
        let r = try ProtoReader(ltc.payload)
        #expect(try r.string(4) == "Litecoin" && r.uint(5) == 3 && r.repeatedUInt32(1) == [Self.h(84), Self.h(2), Self.h(0)])
        let doge = ColdRequests.getPublicKey(path: [Self.h(44), Self.h(3), Self.h(0)], coinName: "Dogecoin", show: false, scriptType: .p2pkh)
        let d = try ProtoReader(doge.payload)
        #expect(try d.string(4) == "Dogecoin" && d.uint(5) == 0)
    }

    // MARK: Pedido UTXO

    @Test("Litecoin e Dogecoin: abertura, entrada e troco iguais aos do trezorlib (P2WPKH e P2PKH)")
    func pedidoUTXO() throws {
        let anterior = try UTXOTransaction(parsing: Self.hex(VetoresPedido.formatoAnterior))
        let casos: [(coin: String, purpose: UInt32, type: UInt32, script: ColdBitcoinOrder.InputScript, change: ColdBitcoinOrder.OutputScript,
                     version: UInt32, signTx: String, input: String, changeHex: String)] = [
            ("Dogecoin", 44, 3, .spendAddress, .payToAddress, 1, "080210011a08446f6765636f696e200128c096b102580060006801",
             "08ac80808008088380808008088080808008080008001220abababababababababababababababababababababababababababababababab180128fdffffff0f30004080cab5ee01a00100",
             "10ac80808008108380808008108080808008100110001880c2d72f2000"),
            ("Litecoin", 84, 2, .spendWitness, .payToWitness, 2, "080210011a084c697465636f696e200228c096b102580060006801",
             "08d480808008088280808008088080808008080008001220abababababababababababababababababababababababababababababababab180128fdffffff0f30034080cab5ee01a00100",
             "10d480808008108280808008108080808008100110001880c2d72f2004"),
        ]
        for caso in casos {
            let h = Self.h
            let entrada = ColdBitcoinOrder.Input(txid: try #require(UTXOTxID(hex: String(repeating: "ab", count: 32))), vout: 1, sequence: 0xFFFF_FFFD,
                                                 path: [h(caso.purpose), h(caso.type), h(0), 0, 0], script: caso.script, amount: 500_000_000)
            #expect(Hex.encode(ColdBitcoinOrder.txInput(entrada)) == caso.input, "\(caso.coin) entrada")
            let troco = ColdBitcoinOrder.Output.change(path: [h(caso.purpose), h(caso.type), h(0), 1, 0], amount: 100_000_000, script: caso.change)
            #expect(Hex.encode(ColdBitcoinOrder.txOutput(troco)) == caso.changeHex, "\(caso.coin) troco")

            // A abertura, com a anterior de verdade do vetor do formato (a entrada aponta para ela).
            let real = ColdBitcoinOrder.Input(txid: anterior.txid, vout: 0, sequence: 0xFFFF_FFFD, path: entrada.path, script: caso.script,
                                              amount: 100_000)
            let order = try ColdBitcoinOrder.build(coinName: caso.coin, chainID: caso.coin.lowercased(), version: caso.version, lockTime: 5_000_000,
                                                   inputs: [real], outputs: [.address("x", amount: 1), troco], previous: [anterior.txid: anterior],
                                                   display: ColdOrderDisplay(amount: 1, assetID: caso.coin.lowercased(), destination: "x", fee: 1))
            #expect(Hex.encode(order.opening.payload) == caso.signTx, "\(caso.coin) abertura")
            #expect(order.family == .bitcoin && order.family.code == 0x01)
        }
    }

    @Test("Dogecoin: o resultado legado (com o scriptSig no pedaco serializado) cabe na faixa aceita; o de Bitcoin nao muda")
    func faixaDoResultadoLegado() {
        let h = Self.h
        func entrada(_ script: ColdBitcoinOrder.InputScript) -> ColdBitcoinOrder.Input {
            ColdBitcoinOrder.Input(txid: UTXOTxID(hex: String(repeating: "ab", count: 32))!, vout: 0, sequence: 0, path: [h(44), h(3), h(0), 0, 0],
                                   script: script, amount: 1)
        }
        let dez = Array(repeating: entrada(.spendAddress), count: 10)
        // 10 entradas P2PKH: uns 235 B cada (148 serializados, 72 da assinatura, moldura) mais as saidas.
        #expect(ColdBitcoinOrder.resultCeiling(inputs: dez, outputs: 2) >= 10 * 235 + 2 * 34 + 60)
        let segwit = Array(repeating: entrada(.spendWitness), count: 10)
        #expect(ColdBitcoinOrder.resultCeiling(inputs: segwit, outputs: 2) == ColdBitcoinOrder.resultEstimate(inputs: 10, outputs: 2) + 200)
    }

    // MARK: Cardano

    static let destino = "addr1q8028tzv9q4hdeyg7zdc4vcm6jj4c7plf0csewmgluy3swqmqlr2xhd2s6w6m3y3r3lruknyu39sa2js2nygaw03ffpsakcdja"
    /// O que o `cardano.sign_tx` do trezorlib manda para este envio (ICARUS, tag 258, troco pelos caminhos).
    static let vetorInit = "0800108994d9ec0218012002280230a0fe0a3884aac3474000480050006001680070017800880100900100980100a80100b00100b80101"
    static let vetorSequencia = [
        "0a2011111111111111111111111111111111111111111111111111111111111111111000",
        "0a2022222222222222222222222222222222222222222222222222222222222222221003",
        "0a6761646472317138303238747a763971346864657967377a64633476636d366a6a346337706c6630637365776d676c7579337377716d716c723278686432733677366d33793372336c72756b6e797533397361326a73326e79676177303366667073616b63646a611880897a2000300038004000",
        "122e080010bc8e80800810978e8080081080808080081000100018bc8e80800818978e8080081880808080081802180018e0a5dd032000300038004000",
        "08bc8e80800808978e80800808808080800808000800",
        "",
        "",
    ]
    static let tiposSequencia: [UInt16] = [321, 321, 322, 322, 315, 317, 317]

    static func semente(_ n: UInt8) -> SecureBytes {
        let s = SecureBytes(capacity: 32)
        s.replaceAll(with: [UInt8](repeating: n, count: 32))
        return s
    }

    static func envio(trocoProprio: Bool = true) throws -> (CardanoTransfer, SecureBytes, ColdOrderDisplay) {
        let chave = semente(5)
        let pagamento = try Ed25519.publicKey(of: chave)
        let stake = try Ed25519.publicKey(of: semente(6))
        let dono = try CardanoAddress.base(paymentKey: trocoProprio ? pagamento : try Ed25519.publicKey(of: semente(7)), stakeKey: stake)
        guard case .success(let troco) = CardanoAddress.parse(dono), case .success(let para) = CardanoAddress.parse(destino) else {
            throw ColdOrderError.unsupported("teste")
        }
        let corpo = CardanoTransactionBody(
            inputs: [CardanoInput(transactionID: [UInt8](repeating: 0x11, count: 32), index: 0),
                     CardanoInput(transactionID: [UInt8](repeating: 0x22, count: 32), index: 3)],
            outputs: [CardanoOutput(address: para.bytes, lovelace: 2_000_000), CardanoOutput(address: troco.bytes, lovelace: 7_820_000)],
            fee: 180_000, ttl: 150_000_900
        )
        let caminho = DerivationPath(components: [h(1852), h(1815), h(0), 0, 0])
        return (CardanoTransfer(body: corpo, path: caminho, publicKey: pagamento), chave,
                ColdOrderDisplay(amount: 2_000_000, assetID: "cardano", destination: destino, fee: 180_000))
    }

    @Test("Cardano: abertura e cada leitura da sequencia iguais as do trezorlib (entradas, saidas, testemunha, dois HostAck)")
    func cardanoIgualAoTrezorlib() throws {
        let (envio, _, mostra) = try Self.envio()
        let order = try ColdCardanoOrder.build(envio, display: mostra)
        #expect(order.family == .cardano && order.family.code == 0x08 && order.kind == .signTransaction)
        #expect(order.opening.type == 320)
        #expect(Hex.encode(order.opening.payload) == Self.vetorInit)
        #expect(order.answers.count == Self.vetorSequencia.count)
        for (i, vetor) in Self.vetorSequencia.enumerated() {
            let resposta = try #require(order.answer(for: .sequence(UInt16(i))))
            #expect(resposta.type == Self.tiposSequencia[i], "posicao \(i)")
            #expect(Hex.encode(resposta.payload) == vetor, "posicao \(i)")
        }
        // O pacote fecha no formato e cabe num toque.
        let pacote = try ColdOrderWire.package(order)
        #expect(pacote[6] == 0x08 && pacote.count == order.contentBytes && ColdOrderLimits.deliveryTaps(bytes: pacote.count) == 1)
    }

    @Test("Cardano: o que a espera mostra tem de ser a primeira saida e a taxa; troco que nao e desta conta nao vira pedido")
    func cardanoRecusas() throws {
        let (envio, _, mostra) = try Self.envio()
        let outroValor = ColdOrderDisplay(amount: 2_000_001, assetID: "cardano", destination: mostra.destination, fee: mostra.fee)
        #expect(throws: ColdOrderError.displayMismatch) { try ColdCardanoOrder.build(envio, display: outroValor) }
        let outraTaxa = ColdOrderDisplay(amount: mostra.amount, assetID: "cardano", destination: mostra.destination, fee: 1)
        #expect(throws: ColdOrderError.displayMismatch) { try ColdCardanoOrder.build(envio, display: outraTaxa) }
        let (alheio, _, mostraAlheio) = try Self.envio(trocoProprio: false)
        #expect(throws: ColdOrderError.unsupported("cardano")) { try ColdCardanoOrder.build(alheio, display: mostraAlheio) }
    }

    static func resultado(_ envio: CardanoTransfer, chave: SecureBytes, hash: [UInt8]? = nil, chavePublica: [UInt8]? = nil) throws -> [ColdOrderMessage] {
        let assinatura = try Ed25519.sign(envio.body.hash, seed: chave)
        return [
            ColdOrderMessage(ColdWireMessage(.cardanoTxWitnessResponse) { w in
                w.uint(1, 1)
                w.bytes(2, chavePublica ?? envio.publicKey)
                w.bytes(3, assinatura)
            }),
            ColdOrderMessage(ColdWireMessage(.cardanoTxBodyHash) { $0.bytes(1, hash ?? envio.body.hash) }),
            ColdOrderMessage(ColdWireMessage(.cardanoSignTxFinished)),
        ]
    }

    @Test("Cardano: a volta so vale com o hash do corpo do app e a testemunha da chave da conta; o resto e recusado")
    func cardanoVolta() throws {
        let (envio, chave, mostra) = try Self.envio()
        let order = try ColdCardanoOrder.build(envio, display: mostra)
        let certo = try Self.resultado(envio, chave: chave)
        #expect(order.expectedResult.bytes.contains(certo.reduce(0) { $0 + $1.payload.count }))
        let assinada = try ColdOrderCheck.signedTransaction(envio, order: order, result: certo)
        let lida = try CardanoSignedTransaction.parse(assinada.raw)
        #expect(lida.body == envio.body && lida.signaturesVerify && assinada.id == Hex.encode(envio.body.hash))

        // O aparelho serializou outro corpo: o hash dele nao e o do app.
        let outroCorpo = try Self.resultado(envio, chave: chave, hash: [UInt8](repeating: 9, count: 32))
        #expect(throws: ColdOrderError.transactionMismatch) { try ColdOrderCheck.signedTransaction(envio, order: order, result: outroCorpo) }
        // Assinado por outra chave.
        let outraChave = try Self.resultado(envio, chave: Self.semente(8))
        #expect(throws: ColdOrderError.signatureMismatch) { try ColdOrderCheck.signedTransaction(envio, order: order, result: outraChave) }
        let outraPublica = try Self.resultado(envio, chave: chave, chavePublica: try Ed25519.publicKey(of: Self.semente(8)))
        #expect(throws: ColdOrderError.signatureMismatch) { try ColdOrderCheck.signedTransaction(envio, order: order, result: outraPublica) }
        // Faltando o fim, ou fora de ordem.
        #expect(throws: ColdOrderError.self) { try ColdOrderCheck.signedTransaction(envio, order: order, result: Array(certo.prefix(2))) }
        #expect(throws: ColdOrderError.self) { try ColdOrderCheck.signedTransaction(envio, order: order, result: [certo[1], certo[0], certo[2]]) }
    }

    @Test("Cardano: o host local do app responde cada leitura do aparelho pela posicao e junta a testemunha e o hash")
    func cardanoHost() throws {
        let (envio, chave, mostra) = try Self.envio()
        let order = try ColdCardanoOrder.build(envio, display: mostra)
        let volta = try Self.resultado(envio, chave: chave)
        var host = ColdOrderHost(order: order)
        let recibo = ColdOrderMessage(ColdWireMessage(.cardanoTxItemAck))
        var enviadas: [ColdOrderMessage] = []
        // Depois da abertura: um recibo por entrada e saida, entao a testemunha, o hash e o fim.
        for _ in 0..<5 {
            guard case .reply(let r) = try host.handle(recibo) else { Issue.record("sem resposta"); return }
            enviadas.append(r)
        }
        guard case .reply(let ack1) = try host.handle(volta[0]), case .reply(let ack2) = try host.handle(volta[1]) else {
            Issue.record("sem HostAck"); return
        }
        #expect(ack1.type == 317 && ack2.type == 317)
        #expect(try host.handle(volta[2]) == .finished)
        #expect(enviadas.map(\.type) == Array(Self.tiposSequencia.prefix(5)))
        #expect(host.result == volta)
        #expect(try ColdOrderCheck.signedTransaction(envio, order: order, result: host.result).raw.isEmpty == false)
    }
}
