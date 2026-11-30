@testable import EscaliburChains
@testable import EscaliburCold
import EscaliburCore
@testable import EscaliburKeys
import Foundation
import Testing

/// O pedido completo e as redes novas contra o EMULADOR da Escalibur Cold (nunca um aparelho), pela conversa da base no
/// UDP do emulador (`ColdDevice.runOrder`): o aparelho pede cada pergunta, o host local do app responde so com a tabela
/// do pedido, o aparelho assina, e o app confere a assinatura contra a propria transacao antes de "transmitir". Prova que
/// a tabela que o montador faz e a que o codigo de assinatura da base pede. O envelope do pacote e os toques por NFC
/// dependem do PEDIDO-FORMATO e da ponte NFC do firmware (ColdNFCEmulatorTests, ESCALIBUR_COLD_PONTE_NFC).
///
/// Pulado sem o emulador. Porta: ESCALIBUR_COLD_PORTA (o auxiliar usa da porta ate porta + 6).
@Suite("Carteira fria: pedido completo e redes contra o emulador", .serialized)
struct ColdOrderEmulatorTests {
    static let frase = Array(repeating: "all", count: 12).joined(separator: " ")
    static let app = ColdHostIdentity(hostName: "Teste do Kit", appName: "Escalibur Wallet")
    static let h = DerivationPathHardened.h

    static func segredo() throws -> WalletSecret {
        let texto = SecureBytes(capacity: 64)
        texto.replaceAll(with: Array(frase.utf8))
        return try WalletSecret.from(phrase: texto, language: .english)
    }

    /// A chave privada de um caminho da frase de teste, para a assinatura deterministica (RFC 6979, sem entropia) que o
    /// aparelho tambem faz.
    static func chavePrivada(_ path: DerivationPath, curve: Curve = .secp256k1) throws -> HDKey {
        let seed = try BIP39.seed(phrase: BIP39.canonical(frase))
        defer { seed.wipe() }
        let master = try HDKey.master(seed: seed, curve: curve)
        defer { master.wipe() }
        return try master.derive(path)
    }

    /// A volta por QR no emulador: o comando `qr-volta` do auxiliar (tools/cold/emulador.py) le, pelo trace da debuglink, o
    /// texto de cada quadro da tela "Signed" ou "Nothing was signed" e responde "OK <quadro 0>|<quadro 1>|..." (o "|" nao
    /// esta no alfabeto do base45). O comando so existe quando o firmware com a volta por QR estiver no emulador; ate la os
    /// testes que o usam ficam desligados (ESCALIBUR_COLD_PEDIDO e ESCALIBUR_COLD_PONTE_NFC).
    static func lerVolta(_ volta: inout ColdQRReturn, emulador: ProcessoEmulador) async throws -> ColdOrderReturn? {
        for _ in 0..<3 {
            let resposta = try await emulador.comando("qr-volta", prazo: 60)
            guard resposta.hasPrefix("OK ") else { continue }
            for quadro in resposta.dropFirst(3).split(separator: "|", omittingEmptySubsequences: false) {
                switch volta.read(String(quadro)) {
                case .finished(let resultado): return resultado
                case .didNotOpen, .invalid: return nil
                default: continue
                }
            }
        }
        return nil
    }

    /// Um envio de Bitcoin pelo planejador do app sobre a conta lida do aparelho: uma moeda numa anterior de mentira (o
    /// aparelho so confere hash e valor), troco pela xpub da conta.
    static func planoBitcoin(_ btc: DerivedAccount, valor: UInt64 = 100_000) throws -> SigningPlan {
        let xpub = try #require(btc.accountXPub)
        let recebe = try xpub.derive([0, 0])
        let anterior = UTXOTransaction(
            version: 2,
            inputs: [UTXOTxIn(outpoint: UTXOOutpoint(txid: UTXOTxID(bytes: Hash.sha256(Array("escalibur cold nfc".utf8)))!, vout: 0),
                              scriptSig: [0x51], sequence: 0xFFFF_FFFF)],
            outputs: [UTXOTxOut(value: 250_000, scriptPubKey: UTXOInputKind.p2wpkh.scriptPubKey(publicKey: recebe.publicKey))],
            lockTime: 0
        )
        let moeda = UTXOCoin(outpoint: UTXOOutpoint(txid: anterior.txid, vout: 0), previousTransaction: anterior.serialized(), confirmations: 6,
                             path: DerivationPath(components: [h(84), h(0), h(0), 0, 0]), publicKey: recebe.publicKey)
        let trocoChave = try xpub.derive([1, 0])
        let troco = UTXOChangeAddress(address: try Address.from(publicKey: trocoChave.publicKey, chain: .bitcoin),
                                      path: DerivationPath(components: [h(84), h(0), h(0), 1, 0]),
                                      publicKey: trocoChave.publicKey, accountKey: xpub)
        return try UTXOPlanner.planSend(
            walletID: UUID(), chain: .bitcoin,
            intent: UTXOSendIntent(destination: Address.Destination(address: "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4", tag: nil),
                                   amount: .exact(BigUInt(valor)), feeRate: UTXOFeeRate(satPerVByte: 5), change: troco),
            network: UTXONetworkState(coins: [moeda], feeEstimates: [UTXOFeeRate(satPerVByte: 8), UTXOFeeRate(satPerVByte: 6)], tipHeight: 968_620)
        )
    }

    /// Tron (TRX e USDT), XRP e Stellar (XLM com memo e USDC) montados sobre as contas lidas do aparelho, com o prazo da
    /// fria (10 minutos). Os campos de rede (bloco de referencia, sequence) sao de mentira: o aparelho nao os confere, so
    /// assina; nada vai para a rede.
    static func casosLedger(_ contas: [DerivedAccount]) throws -> [(String, ColdOrder, any SignableTransaction)] {
        let agora = Int64(Date().timeIntervalSince1970 * 1000)
        let tronConta = try #require(contas.first { $0.chainID == Chain.tron.id })
        let dono = try #require(TronAddress(base58: tronConta.address))
        let destinoTron = try #require(TronAddress(base58: "TJRabPrwbZy45sbavfcjinPJC18kjpRTv8"))
        func tron(_ contrato: TronContract, feeLimit: BigUInt = 0) throws -> TronTransaction {
            let raw = try TronRawTransaction(refBlockBytes: [0x12, 0x34], refBlockHash: [1, 2, 3, 4, 5, 6, 7, 8], expiration: agora + 600_000,
                                             contract: contrato, timestamp: agora, feeLimit: feeLimit)
            return try TronTransaction(raw: raw, path: tronConta.path, publicKey: tronConta.publicKey)
        }
        let trx = try tron(.transfer(owner: dono, to: destinoTron, amount: 1_500_000))
        let usdt = try tron(.triggerSmartContract(owner: dono, contract: TRC20.usdt.contract, callValue: 0,
                                                  data: try TRC20.transferCalldata(to: destinoTron, amount: 2_000_000)), feeLimit: 30_000_000)

        let xrpConta = try #require(contas.first { $0.chainID == Chain.xrpl.id })
        let xrp = try XRPLTransaction(
            signer: try XRPLSigner(path: xrpConta.path, publicKey: xrpConta.publicKey),
            body: .payment(try XRPLPayment(destination: "rBKz5MC2iXdoS3XgnNSYmF69K1Yo4NS3Ws", amount: .xrp(drops: 1_500_000), destinationTag: 7)),
            fee: 12, sequence: 25, lastLedgerSequence: 99_000_150
        )

        let xlmConta = try #require(contas.first { $0.chainID == Chain.stellar.id })
        let origem = try StellarAccountID(publicKey: xlmConta.publicKey)
        let destinoXLM = try #require(StellarAccountID(address: "GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN"))
        let fim = UInt64(Date().timeIntervalSince1970) + 600
        func stellar(_ corpo: StellarOperation.Body, memo: StellarMemo) throws -> StellarTransaction {
            let tx = try StellarTx(source: StellarMuxedAccount(account: origem), fee: 100, sequence: 4_000_000_000_001,
                                   timeBounds: StellarTimeBounds(minTime: 0, maxTime: fim), memo: memo, operations: [StellarOperation(corpo)])
            return StellarTransaction(tx: tx, path: xlmConta.path, signer: origem)
        }
        let xlm = try stellar(.payment(destination: StellarMuxedAccount(account: destinoXLM), asset: .native, amount: 25_000_000),
                              memo: .text(Array("Escalibur".utf8)))
        let usdc = try StellarAsset(code: "USDC", issuer: "GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN")
        let xlmUSDC = try stellar(.payment(destination: StellarMuxedAccount(account: try #require(StellarAccountID(address: "GCKFBEIYV2U22IO2BJ4KVJOIP7XPWQGQFKKWXR6DOSJBV7STMAQSMTGG"))),
                                           asset: usdc, amount: 12_340_000), memo: .none)

        return [
            ("TRX", try ColdTronOrder.build(trx, display: ColdOrderDisplay(amount: 1_500_000, assetID: "tron", destination: destinoTron.base58, fee: nil)), trx),
            ("USDT TRC-20", try ColdTronOrder.build(usdt, display: ColdOrderDisplay(amount: 2_000_000, assetID: "usdt-tron", destination: destinoTron.base58,
                                                                                     fee: 30_000_000)), usdt),
            ("XRP", try ColdXRPOrder.build(xrp, display: ColdOrderDisplay(amount: 1_500_000, assetID: "xrpl", destination: "rBKz5MC2iXdoS3XgnNSYmF69K1Yo4NS3Ws",
                                                                          fee: 12)), xrp),
            ("XLM", try ColdStellarOrder.build(xlm, display: ColdOrderDisplay(amount: 25_000_000, assetID: "stellar", destination: destinoXLM.address, fee: 100)), xlm),
            ("USDC Stellar", try ColdStellarOrder.build(xlmUSDC, display: ColdOrderDisplay(amount: 12_340_000, assetID: "usdc-stellar",
                                                                                           destination: "GCKFBEIYV2U22IO2BJ4KVJOIP7XPWQGQFKKWXR6DOSJBV7STMAQSMTGG", fee: 100)),
             xlmUSDC),
        ]
    }

    /// A assinatura deterministica (RFC 6979) da chave da frase de teste para a transacao do plano: o que o aparelho tem de
    /// devolver, byte a byte.
    static func assinaturaLocal(_ tx: any SignableTransaction) throws -> SignedTransaction {
        var assinaturas: [ProducedSignature] = []
        for pedido in tx.signingRequests {
            let chave = try chavePrivada(pedido.path, curve: pedido.curve)
            defer { chave.wipe() }
            if pedido.scheme == .ed25519 {
                assinaturas.append(ProducedSignature(bytes: try Ed25519.sign(pedido.payload, seed: chave.key, hedged: false)))
            } else if pedido.scheme == .ecdsaRecoverable {
                let (c, id) = try Secp256k1.signRecoverable(digest: pedido.payload, privateKey: chave.key)
                assinaturas.append(ProducedSignature(bytes: c, recoveryID: id))
            } else {
                assinaturas.append(ProducedSignature(bytes: try Secp256k1.signDER(digest: pedido.payload, privateKey: chave.key)))
            }
        }
        return try tx.assemble(with: assinaturas)
    }

    @Test("Contas de todas as redes que o aparelho le iguais as da carteira quente; envio BTC e EVM assinados no aparelho e conferidos",
          .enabled(if: EmuladorCold.disponivel, "emulador da Escalibur Cold nao encontrado nesta maquina"),
          .timeLimit(.minutes(10)))
    func pedidoCompleto() async throws {
        let emulador = try ProcessoEmulador(porta: EmuladorCold.porta)
        defer { emulador.encerra() }
        try await emulador.esperaPronto()
        let diario = InteracaoEmulador.Diario()
        let aparelho = ColdDevice(transport: try TransporteUDP(porta: EmuladorCold.porta), credentials: CredenciaisEmMemoria(),
                                  host: Self.app, interaction: InteracaoEmulador(emulador: emulador, diario: diario))
        try await aparelho.connect()
        let sessao = try await aparelho.openSession(deriveCardano: true)

        // 1. As contas: Bitcoin, EVM e as cinco redes novas, iguais as que a carteira quente deriva da mesma frase.
        let fria = try await aparelho.readAccounts(in: sessao)
        let quente = try AccountDeriver.derive(try Self.segredo(), chains: ColdDevice.readableChains).accounts
        #expect(fria.missing.isEmpty, "o emulador nao respondeu: \(fria.missing)")
        for chain in ColdDevice.readableChains {
            let a = fria.accounts.first { $0.chainID == chain.id }
            let b = quente.first { $0.chainID == chain.id }
            #expect(a != nil && a?.address == b?.address, "\(chain.id): aparelho \(a?.address ?? "-") | quente \(b?.address ?? "-")")
            #expect(a?.path == b?.path)
            // Tron e XRP tambem: o aparelho manda a chave publica junto do endereco desde 25/11/2026.
            #expect(a?.publicKey == b?.publicKey, "\(chain.id)")
        }
        for chain in ColdDevice.otherChains {
            print("\(chain.id): \(fria.accounts.first { $0.chainID == chain.id }?.address ?? "-")")
        }

        // 2. Bitcoin pelo planejador do app: uma moeda numa anterior de mentira (o aparelho so confere hash e valor), troco
        //    pela xpub lida do aparelho.
        let btc = try #require(fria.accounts.first { $0.chainID == Chain.bitcoin.id })
        let xpub = try #require(btc.accountXPub)
        let recebe = try xpub.derive([0, 0])
        let anterior = UTXOTransaction(
            version: 2,
            inputs: [UTXOTxIn(outpoint: UTXOOutpoint(txid: UTXOTxID(bytes: Hash.sha256(Array("escalibur cold".utf8)))!, vout: 0),
                              scriptSig: [0x51], sequence: 0xFFFF_FFFF)],
            outputs: [UTXOTxOut(value: 7_000, scriptPubKey: UTXOScript.p2pkh([UInt8](repeating: 9, count: 20))),
                      UTXOTxOut(value: 250_000, scriptPubKey: UTXOInputKind.p2wpkh.scriptPubKey(publicKey: recebe.publicKey))],
            lockTime: 0
        )
        let moeda = UTXOCoin(outpoint: UTXOOutpoint(txid: anterior.txid, vout: 1), previousTransaction: anterior.serialized(), confirmations: 6,
                             path: DerivationPath(components: [Self.h(84), Self.h(0), Self.h(0), 0, 0]), publicKey: recebe.publicKey)
        let trocoChave = try xpub.derive([1, 0])
        let troco = UTXOChangeAddress(address: try Address.from(publicKey: trocoChave.publicKey, chain: .bitcoin),
                                      path: DerivationPath(components: [Self.h(84), Self.h(0), Self.h(0), 1, 0]),
                                      publicKey: trocoChave.publicKey, accountKey: xpub)
        let plano = try UTXOPlanner.planSend(
            walletID: UUID(), chain: .bitcoin,
            intent: UTXOSendIntent(destination: Address.Destination(address: "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4", tag: nil),
                                   amount: .exact(100_000), feeRate: UTXOFeeRate(satPerVByte: 5), change: troco),
            network: UTXONetworkState(coins: [moeda], feeEstimates: [UTXOFeeRate(satPerVByte: 8), UTXOFeeRate(satPerVByte: 6)], tipHeight: 968_620)
        )
        let pedidos = try ColdOrderBuilder.build(plano)
        #expect(pedidos.count == 1)
        let telasAntes = await diario.telas.count
        let resultadoBTC = try await aparelho.runOrder(pedidos[0], in: sessao)
        let btcAssinada = try ColdOrderCheck.signedTransactions(plan: plano, orders: pedidos, results: [resultadoBTC])[0]
        print("BTC \(btcAssinada.id) \(btcAssinada.raw.count) B, \(await diario.telas.count - telasAntes) telas confirmadas")
        // O mesmo que a chave da frase assina, deterministicamente (RFC 6979): o aparelho nao assinou outra coisa.
        let utxo = try #require(plano.transactions.first as? UTXOSignableTransaction)
        let chave = try Self.chavePrivada(utxo.signingRequests[0].path)
        defer { chave.wipe() }
        let local = try utxo.assemble(with: [ProducedSignature(bytes: try Secp256k1.signDER(digest: utxo.signingRequests[0].payload, privateKey: chave.key))])
        #expect(local.raw == btcAssinada.raw)
        #expect(pedidos[0].expectedResult.bytes.contains(resultadoBTC.reduce(0) { $0 + $1.payload.count }))

        // 3. EVM (Ethereum, EIP-1559, envio nativo), conta lida do aparelho.
        let eth = try #require(fria.accounts.first { $0.chainID == Chain.ethereum.id })
        let conta = try EVMAccount(path: eth.path, publicKey: eth.publicKey)
        let para = try EVMAddress("0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed")
        let tx = try EVMTransaction(chain: .ethereum, account: conta, nonce: 4, fee: .eip1559(maxPriorityFeePerGas: 1_000_000_000, maxFeePerGas: 30_000_000_000),
                                    gasLimit: 21_000, to: para, value: BigUInt(10_000_000_000_000_000), data: [])
        let pedidoEVM = try ColdEVMOrder.build(tx, display: ColdOrderDisplay(amount: tx.value, assetID: "ethereum", destination: para.checksummed,
                                                                             fee: tx.maxExecutionCost))
        let resultadoEVM = try await aparelho.runOrder(pedidoEVM, in: sessao)
        let evmAssinada = try ColdOrderCheck.signedTransaction(tx, order: pedidoEVM, result: resultadoEVM)
        let chaveEVM = try Self.chavePrivada(conta.path)
        defer { chaveEVM.wipe() }
        let (compacta, id) = try Secp256k1.signRecoverable(digest: tx.signingDigest, privateKey: chaveEVM.key)
        #expect(try tx.assemble(with: [ProducedSignature(bytes: compacta, recoveryID: id)]).raw == evmAssinada.raw)
        print("EVM \(evmAssinada.id)")

        // 3b. Token ERC-20 (transfer do USDT da Ethereum): o mesmo montador EVM, com os dados da chamada. O aparelho mostra o
        //     token como fora da lista (sem definicoes) e assina o que leu.
        let usdt = try EVMAddress("0xdac17f958d2ee523a2206206994597c13d831ec7")
        let chamada = [UInt8](hex: "a9059cbb")! + [UInt8](repeating: 0, count: 12) + para.bytes + BigUInt(5_000_000).bigEndianBytes(padTo: 32)!
        let token = try EVMTransaction(chain: .ethereum, account: conta, nonce: 5, fee: .eip1559(maxPriorityFeePerGas: 1_000_000_000, maxFeePerGas: 30_000_000_000),
                                       gasLimit: 65_000, to: usdt, value: 0, data: chamada)
        let pedidoToken = try ColdEVMOrder.build(token, display: ColdOrderDisplay(amount: 5_000_000, assetID: "usdt", destination: para.checksummed,
                                                                                  fee: token.maxExecutionCost))
        let resultadoToken = try await aparelho.runOrder(pedidoToken, in: sessao)
        let tokenAssinado = try ColdOrderCheck.signedTransaction(token, order: pedidoToken, result: resultadoToken)
        #expect(tokenAssinado.raw == (try Self.assinaturaLocal(token)).raw)
        print("ERC-20 \(tokenAssinado.id)")

        // 3c. Solana: transferencia de 0,01 SOL montada pelo app, assinada no aparelho, conferida pela mensagem e pela chave.
        let sol = try #require(fria.accounts.first { $0.chainID == Chain.solana.id })
        let de = try SolanaPublicKey(bytes: sol.publicKey)
        let mensagem = try SolanaMessage.compileLegacy(
            payer: de, instructions: [SolanaSystemInstruction.transfer(from: de, to: try SolanaPublicKey(bytes: [UInt8](repeating: 0x22, count: 32)),
                                                                      lamports: 10_000_000)],
            recentBlockhash: try SolanaBlockhash(bytes: [UInt8](repeating: 0x33, count: 32)))
        let txSol = try SolanaTransaction(message: mensagem, signerPath: sol.path, signer: de, lastValidBlockHeight: 1)
        let pedidoSol = try ColdSolanaOrder.build(txSol, display: ColdOrderDisplay(amount: 10_000_000, assetID: "solana", destination: "", fee: 0))
        let resultadoSol = try await aparelho.runOrder(pedidoSol, in: sessao)
        let solAssinada = try ColdOrderCheck.signedTransaction(txSol, order: pedidoSol, result: resultadoSol)
        // O Ed25519 do Kit (CryptoKit) nao e deterministico: a prova e a conferencia do app (acima), a da chave guardada.
        #expect(solAssinada.raw.count == 1 + 64 + txSol.messageBytes.count)
        print("Solana \(solAssinada.id)")

        // 3d. Tron (TRX e USDT), XRP e Stellar (XLM e USDC): o aparelho remonta a transacao a partir dos campos e assina; o
        //     app confere a assinatura contra o digesto da SUA transacao (no XRP, tambem a transacao serializada).
        for (nome, pedido, tx) in try Self.casosLedger(fria.accounts) {
            let resultado = try await aparelho.runOrder(pedido, in: sessao)
            let assinada = try ColdOrderCheck.signedTransaction(tx, order: pedido, result: resultado)
            #expect(pedido.expectedResult.bytes.contains(resultado.reduce(0) { $0 + $1.payload.count }), "\(nome)")
            if !(tx is StellarTransaction) { #expect(assinada.raw == (try Self.assinaturaLocal(tx)).raw, "\(nome): nao e a assinatura da frase") }
            print("\(nome) \(assinada.id)")
        }

        // 3e. Um app comprometido muda o pedido depois de montado (outro valor no contrato Tron, outro valor no XRP): o
        //     aparelho mostra e assina o que recebeu, mas o app confere contra a SUA transacao e nada sai.
        let ledger = try Self.casosLedger(fria.accounts)
        for (nome, pedido, tx) in [ledger[0], ledger[2]] {
            let adulterado = try trocarValor(pedido, de: nome == "TRX" ? 1_500_000 : 1_500_000, para: 1_400_000)
            #expect(adulterado != pedido, "\(nome): a troca nao achou o valor")
            let resultado = try await aparelho.runOrder(adulterado, in: sessao)
            #expect(throws: ColdOrderError.self, "\(nome)") { try ColdOrderCheck.signedTransaction(tx, order: adulterado, result: resultado) }
            print("\(nome) adulterado: o aparelho assinou o que recebeu, o app recusou")
        }

        // 4. Um pedido adulterado depois de montado (outro valor na saida do destino): o aparelho mostra e assina o que
        //    recebeu, mas o app confere contra a SUA transacao e nao transmite.
        let adulterado = try trocarValor(pedidos[0], de: 100_000, para: 90_000)
        do {
            let resultado = try await aparelho.runOrder(adulterado, in: sessao)
            #expect(throws: ColdOrderError.self) { try ColdOrderCheck.signedTransactions(plan: plano, orders: [adulterado], results: [resultado]) }
        } catch {
            // O aparelho recusar (entradas e saidas que nao fecham) tambem e certo: nada foi assinado.
            print("adulterado recusado pelo aparelho: \(error)")
        }

        _ = try await emulador.comando("eco")
        let erros = await diario.erros
        #expect(erros.isEmpty, "o auxiliar nao conseguiu confirmar: \(erros)")
        print("telas: \(await diario.telas.map { $0.name ?? "?" })")
    }

    /// O mesmo pedido com o valor de uma saida trocado na tabela, ou, no Tron e no XRP, no contrato e na abertura (o que
    /// um app comprometido poderia tentar).
    func trocarValor(_ order: ColdOrder, de antes: UInt64, para depois: UInt64) throws -> ColdOrder {
        if order.family == .tron || order.family == .xrp {
            func varint(_ v: UInt64) -> [UInt8] {
                var out: [UInt8] = []
                var x = v
                while x >= 0x80 { out.append(UInt8(x & 0x7F) | 0x80); x >>= 7 }
                out.append(UInt8(x))
                return out
            }
            // TronTransferContract.amount e RipplePayment.amount: os dois sao o campo 3/1 em varint.
            let campo: UInt8 = order.family == .tron ? 0x18 : 0x08
            let velho = [campo] + varint(antes), novo = [campo] + varint(depois)
            func troca(_ m: ColdOrderMessage) -> ColdOrderMessage {
                guard let r = m.payload.firstRange(of: velho), velho.count == novo.count else { return m }
                var p = m.payload
                p.replaceSubrange(r, with: novo)
                return ColdOrderMessage(type: m.type, payload: p)
            }
            return ColdOrder(kind: order.kind, family: order.family, chainID: order.chainID,
                             opening: order.family == .xrp ? troca(order.opening) : order.opening,
                             answers: order.answers.map { ColdOrderAnswer(key: $0.key, message: order.family == .tron ? troca($0.message) : $0.message) },
                             display: order.display, expectedResult: order.expectedResult)
        }
        func varint(_ v: UInt64) -> [UInt8] {
            var out: [UInt8] = []
            var x = v
            while x >= 0x80 { out.append(UInt8(x & 0x7F) | 0x80); x >>= 7 }
            out.append(UInt8(x))
            return out
        }
        let velho = [0x18] + varint(antes), novo = [0x18] + varint(depois)
        let respostas = order.answers.map { answer -> ColdOrderAnswer in
            guard case .bitcoin(.output, let hash, _) = answer.key, hash.isEmpty,
                  let range = answer.message.payload.firstRange(of: velho), velho.count == novo.count else { return answer }
            var payload = answer.message.payload
            payload.replaceSubrange(range, with: novo)
            return ColdOrderAnswer(key: answer.key, message: ColdOrderMessage(type: answer.message.type, payload: payload))
        }
        return ColdOrder(kind: order.kind, family: order.family, chainID: order.chainID, opening: order.opening, answers: respostas,
                         display: order.display, expectedResult: order.expectedResult)
    }
}

/// O pedido completo pelo FORMATO (PEDIDO-FORMATO 6) contra o emulador do lote do pedido (`firmware-pedido`): entrega o
/// pacote num canal, o dono confere e desliza (o auxiliar aperta as telas da base), e outro canal com a mesma credencial
/// busca a resposta guardada, que o app confere antes de "transmitir". Pulado ate o emulador desse lote existir:
/// ESCALIBUR_COLD_PEDIDO=1 e ESCALIBUR_COLD_FIRMWARE apontando para a pasta do firmware com o pedido compilado.
@Suite("Carteira fria: pedido completo pelo formato contra o emulador", .serialized)
struct ColdOrderFormatEmulatorTests {
    static var ligado: Bool { EmuladorCold.disponivel && ProcessInfo.processInfo.environment["ESCALIBUR_COLD_PEDIDO"] == "1" }

    @Test("Entregar, conferir no aparelho, buscar e conferir a assinatura (Bitcoin e EVM)",
          .enabled(if: ligado, "emulador com o pedido completo ainda nao existe (ESCALIBUR_COLD_PEDIDO=1)"),
          .timeLimit(.minutes(10)))
    func pedidoPeloFormato() async throws {
        let emulador = try ProcessoEmulador(porta: EmuladorCold.porta)
        defer { emulador.encerra() }
        try await emulador.esperaPronto()
        let credenciais = CredenciaisEmMemoria()
        let diario = InteracaoEmulador.Diario()
        let interacao = InteracaoEmulador(emulador: emulador, diario: diario)
        let primeiro = ColdDevice(transport: try TransporteUDP(porta: EmuladorCold.porta), credentials: credenciais, host: ColdOrderEmulatorTests.app,
                                  interaction: interacao)
        let conexao = try await primeiro.connect()
        let aparelho = try #require(conexao.deviceStaticPublicKey)
        let sessao = try await primeiro.openSession()
        let contas = try await primeiro.readAccounts(in: sessao)
        await primeiro.disconnect()

        let eth = try #require(contas.accounts.first { $0.chainID == Chain.ethereum.id })
        let conta = try EVMAccount(path: eth.path, publicKey: eth.publicKey)
        let para = try EVMAddress("0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed")
        let tx = try EVMTransaction(chain: .ethereum, account: conta, nonce: 9, fee: .eip1559(maxPriorityFeePerGas: 1_000_000_000, maxFeePerGas: 30_000_000_000),
                                    gasLimit: 21_000, to: para, value: BigUInt(10_000_000_000_000_000), data: [])
        let pedido = try ColdEVMOrder.build(tx, display: ColdOrderDisplay(amount: tx.value, assetID: "ethereum", destination: para.checksummed, fee: 0))
        let pacote = try ColdOrderWire.package(pedido)

        // Toque 1: um canal com a credencial, a entrega na sessao 0.
        let entrega = ColdDevice(transport: try TransporteUDP(porta: EmuladorCold.porta), credentials: credenciais, host: ColdOrderEmulatorTests.app,
                                 interaction: interacao)
        try await entrega.connect(allowPairing: false, expectedDevice: aparelho)
        var volta = ColdQRReturn(orderID: ColdOrderWire.orderID(pacote))
        #expect(try await entrega.deliver(package: pacote, resume: false, returnKey: volta.publicKey) == .complete)
        await entrega.disconnect()

        // O dono confere e desliza (o auxiliar aperta cada tela da revisao); a assinatura volta nos QR cifrados da tela "Signed",
        // lidos pelo trace da debuglink.
        _ = try await emulador.comando("assina Signed", prazo: 150)
        let resultado = try await ColdOrderEmulatorTests.lerVolta(&volta, emulador: emulador)
        guard case .signed(let mensagens) = resultado else { Issue.record("sem assinatura: \(resultado)"); return }
        let assinada = try ColdOrderCheck.signedTransaction(tx, order: pedido, result: mensagens)
        print("EVM pelo formato: \(assinada.id)")
    }
}
