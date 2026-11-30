@testable import EscaliburChains
@testable import EscaliburCold
import EscaliburCore
import Foundation
import Testing

/// As redes de envio novas pela fria (PEDIDO-FORMATO.md, "Redes novas pela fria"): NEAR (09), Aptos (0A), Sui (0B), TON (0C)
/// e Polkadot (0D). O pacote que o app monta da abertura e, byte a byte, o dos vetores do firmware (`tools/pedido_lib.py`,
/// frase "all" x 12, transacoes do Kit), e a volta so passa com a assinatura da chave da conta.
@Suite("Carteira fria: redes de envio novas")
struct ColdNewNetworkOrderTests {
    static let vetores: [(String, ColdOrder.Family, ColdMessageType, Chain, String, String)] = [
        ("near", .near, .nearSignTx, Chain.near, "d73d4eddece746ee07acc115091f7fe8dcdf175032c2058937d166cff2ad790b",
         "4553435001010900000000ff00010000010000cb4e8808ac80808008088d8380800808808080800812b401400000003732376166656535643039343939633536656133396566626534636434663566636434623162393331343362646537383439653537656435356539383134353600727afee5d09499c56ea39efbe4cd4f5fcd4b1b93143bde7849e57ed55e9814560590ea3f5cc500000e000000657363616c696275722e6e65617209090909090909090909090909090909090909090909090909090909090909090100000003000080716433b629a33d010000000000d73d4eddece746ee07acc115091f7fe8dcdf175032c2058937d166cff2ad790b"),
        ("aptos", .aptos, .aptosSignTx, Chain.aptos, "5f7bdb29a5e7e540f5faa4556c20d9a66cbca8ba09524147151854a48d85eebc",
         "4553435001010a00000000fc00010000010000c84e9208ac8080800808fd8480800808808080800808808080800808808080800812a501db3d33094a6d31436739ef679c379c793a5656a25cf997c929b667244051a6b907000000000000000200000000000000000000000000000000000000000000000000000000000000010d6170746f735f6163636f756e74087472616e736665720002206ee995262e7dd5e28ade07309607f34bc542e667d6cc3c97277a33249a9c91b30815cd5b0700000000d00700000000000064000000000000000081246900000000015f7bdb29a5e7e540f5faa4556c20d9a66cbca8ba09524147151854a48d85eebc"),
        ("sui", .sui, .suiSignTx, Chain.sui, "5008dc92e25f1ce436301879c8278a08693372097bcfbee655a43778f3096413",
         "4553435001010b000000013a00010000010001064e9c08ac8080800808908680800808808080800808808080800808808080800812e301000002000800f9029500000000002067b5399d839aacdaddd435069f90f6914ee7a9b286edf5f96cc10d2a17cecb6c02020001010000010103000000000101003c34fc4801d2875cd9fb148c8ffe5121b302ec7928c1024cb30ce193e417ec43011010101010101010101010101010101010101010101010101010101010101010801a0600000000002020202020202020202020202020202020202020202020202020202020202020203c34fc4801d2875cd9fb148c8ffe5121b302ec7928c1024cb30ce193e417ec43ee0200000000000040ab3c00000000000185030000000000005008dc92e25f1ce436301879c8278a08693372097bcfbee655a43778f3096413"),
        ("ton_comentario", .ton, .tonSignTx, Chain.ton, "d75562a84aba4f38463d93ebde7131229c2536239ee330162f81ab1e3c34b63a",
         "4553435001010c00000000b2000100000100007e4ea608ac8080800808df848080080880808080081266b5ee9c7241010301005700011c29a9a3176924817800000003000301016842002d098408d88a8cd9a8b853ff0110ee2f89e583ca7e692d84b3cb0ac7fcd9a4fda24ca7cd000000000000000000000000000102001a0000000070656469646f20343223b2bd5b1800d75562a84aba4f38463d93ebde7131229c2536239ee330162f81ab1e3c34b63a"),
        ("ton_usdt", .ton, .tonSignTx, Chain.ton, "1e42037570739e19fa9f82e92f957e4671749783b4cc7af03790cd391bc89427",
         "4553435001010c000000011600010000010000e24ea608ac8080800808df8480800808808080800812c901b5ee9c724101060100ba0001217369676e7fffff116924817800000003a001020a0ec3c86d0302030000016862005840d7c6af299dd0f1e066c730a5735a53ccde15b26a7adad14d5642aa40edf1a017d78400000000000000000000000000010401aa0f8a7ea50000000069248100401851960800b4261023622a3366a2e14ffc0443b8be27960f29f9a4b612cf2c2b1ff36693f7003bff30d54dc220e9ada184f729a7e29af6df61dbbfb91db4bda34a8efe484df74203050014000000006d656d6f2037b082ebe418011e42037570739e19fa9f82e92f957e4671749783b4cc7af03790cd391bc89427"),
        ("polkadot", .polkadot, .polkadotSignTx, Chain.polkadot, "defac699e6ac8a130053299376bfa4a8058e91ef0e0118fc2af47aca9ed0c471",
         "4553435001010d00000000ce000100000100009a4eb008ac8080800808e28280800808808080800808808080800808808080800812780a03008aa8e93c32745569f8986c4025582efb9254bbde741b28a5f18b1a80f6bb229607341cdcdf02f7031000000008981e000f00000068d56f15f85d3136970ec16946040bc1752654e906147f7e43e9d539d7c3de2fabababababababababababababababababababababababababababababababab00defac699e6ac8a130053299376bfa4a8058e91ef0e0118fc2af47aca9ed0c471"),
    ]

    @Test("Os seis vetores do firmware: a abertura que o app monta (caminho, serialized_tx, versao da TON) da o mesmo pacote e o mesmo pedido_id")
    func vetoresDoFirmware() throws {
        #expect(Self.vetores.count == 6)
        for (nome, familia, tipo, chain, id, hex) in Self.vetores {
            let pacote = try #require(Hex.decode(hex))
            let lido = try ColdOrderWire.read(pacote)
            #expect(lido.family == familia.code && lido.kind == 1 && lido.answers.isEmpty && lido.opening.type == tipo.rawValue, "\(nome)")
            let abertura = try ProtoReader(lido.opening.payload)
            let caminho = try abertura.repeatedUInt32(1)
            let bytes = try #require(try abertura.bytes(2))
            #expect(caminho == DefaultPaths.path(for: chain).components, "\(nome): caminho")
            let versao = try abertura.uint(3)
            var extra: ((inout ProtoWriter) -> Void)?
            if familia == .ton {
                // A TON leva sempre a versao da carteira (0 = V4R2, 1 = V5R1), como o montador do app escreve.
                let v = try #require(versao, "\(nome): versao")
                extra = { $0.uint(3, v) }
            } else {
                #expect(versao == nil, "\(nome)")
            }
            let order = ColdNewNetworkOrder.order(familia, type: tipo, chain: chain, path: caminho, serialized: bytes, extra: extra,
                                                  display: ColdOrderDisplay(amount: 0, assetID: chain.id, destination: "", fee: nil))
            let refeito = try ColdOrderWire.package(order)
            #expect(refeito == pacote, "\(nome): pacote")
            #expect(Hex.encode(ColdOrderWire.orderID(refeito)) == id, "\(nome): pedido_id")
        }
    }

    static func near(seed: SecureBytes = ColdOrderTests.chave(4)) throws -> NEARTransfer {
        let key = try Ed25519.publicKey(of: seed)
        guard case .success(let signer) = NEARAccountID.parse(Hex.encode(key)),
              case .success(let receiver) = NEARAccountID.parse("escalibur.near") else { throw ColdOrderError.malformedResult("conta") }
        let fields = NEARTransferFields(signer: signer, publicKey: key, nonce: 7, receiver: receiver,
                                        blockHash: [UInt8](repeating: 9, count: 32), deposit: BigUInt(decimal: "1500000000000000000000000")!)
        return try NEARTransfer(fields: fields, path: DefaultPaths.path(for: .near))
    }

    static func resposta(_ tipo: ColdMessageType, _ assinatura: [UInt8]) -> ColdOrderMessage {
        ColdOrderMessage(ColdWireMessage(tipo) { $0.bytes(1, assinatura) })
    }

    @Test("NEAR: o Borsh do Kit vai inteiro na abertura; a volta so passa com a Ed25519 da conta sobre o hash do app")
    func nearVolta() throws {
        let tx = try Self.near()
        let order = try ColdNewNetworkOrder.build(tx, display: ColdOrderDisplay(amount: tx.fields.deposit, assetID: "near", destination: "escalibur.near", fee: nil))
        #expect(order.family.code == 0x09 && order.answers.isEmpty)
        #expect(try ProtoReader(order.opening.payload).bytes(2) == (try tx.fields.serialized()))
        let assinatura = try Ed25519.sign(try tx.fields.hash(), seed: ColdOrderTests.chave(4))
        let assinada = try ColdOrderCheck.signedTransaction(tx, order: order, result: [Self.resposta(.nearTxSignature, assinatura)])
        #expect(assinada == (try tx.assemble(with: [ProducedSignature(bytes: assinatura)])))
        #expect(throws: ColdOrderError.signatureMismatch) {
            try ColdOrderCheck.signedTransaction(tx, order: order, result: [Self.resposta(.nearTxSignature, try Ed25519.sign(try tx.fields.hash(), seed: ColdOrderTests.chave(5)))])
        }
        #expect(throws: ColdOrderError.self) {
            try ColdOrderCheck.signedTransaction(tx, order: order, result: [Self.resposta(.aptosTxSignature, assinatura)])
        }
        // O host local: a assinatura fecha o fluxo.
        var host = ColdOrderHost(order: order)
        #expect(try host.handle(Self.resposta(.nearTxSignature, assinatura)) == .finished)
    }

    @Test("A espera e os bytes: valor e destino conferidos contra os campos montados em NEAR, Aptos, Sui, TON (TON e USDT) e Polkadot")
    func esperaContraBytes() throws {
        func display(_ amount: BigUInt, _ destination: String) -> ColdOrderDisplay {
            ColdOrderDisplay(amount: amount, assetID: "x", destination: destination, fee: nil)
        }
        let key = [UInt8](repeating: 0x11, count: 32)
        // NEAR
        let near = try Self.near()
        _ = try ColdNewNetworkOrder.build(near, display: display(near.fields.deposit, "escalibur.near"))
        #expect(throws: ColdOrderError.displayMismatch) { try ColdNewNetworkOrder.build(near, display: display(near.fields.deposit + 1, "escalibur.near")) }
        #expect(throws: ColdOrderError.displayMismatch) { try ColdNewNetworkOrder.build(near, display: display(near.fields.deposit, "outro.near")) }
        // Aptos
        let dono = try AptosAddress(ed25519PublicKey: key)
        let destinoAptos = try #require(AptosAddress(bytes: [UInt8](repeating: 0x22, count: 32)))
        let raw = AptosRawTransaction(sender: dono, sequenceNumber: 2, recipient: destinoAptos, amount: 123_456_789, maxGasAmount: 2_000,
                                      gasUnitPrice: 100, expirationTimestampSecs: 1_764_000_000, chainID: 1)
        let aptos = try AptosTransfer(raw: raw, path: DefaultPaths.path(for: .aptos), publicKey: key)
        _ = try ColdNewNetworkOrder.build(aptos, display: display(123_456_789, destinoAptos.hex))
        #expect(throws: ColdOrderError.displayMismatch) { try ColdNewNetworkOrder.build(aptos, display: display(123_456_788, destinoAptos.hex)) }
        #expect(throws: ColdOrderError.displayMismatch) { try ColdNewNetworkOrder.build(aptos, display: display(123_456_789, dono.hex)) }
        // Sui
        let remetente = try SuiAddress(ed25519PublicKey: key)
        let destinoSui = try #require(SuiAddress(bytes: [UInt8](repeating: 0x33, count: 32)))
        let gas = SuiGasData(payment: [try SuiObjectRef(objectID: remetente, version: 7, digest: [UInt8](repeating: 0x44, count: 32))],
                             owner: remetente, price: 750, budget: 3_000_000)
        let dados = SuiTransactionData.payFromGas(sender: remetente, recipient: destinoSui, amount: 2_500_000_000, gas: gas, expiration: .epoch(900))
        let sui = try SuiTransfer(data: dados, path: DefaultPaths.path(for: .sui), publicKey: key)
        _ = try ColdNewNetworkOrder.build(sui, display: display(2_500_000_000, destinoSui.hex))
        #expect(throws: ColdOrderError.displayMismatch) { try ColdNewNetworkOrder.build(sui, display: display(2_500_000_001, destinoSui.hex)) }
        #expect(throws: ColdOrderError.displayMismatch) { try ColdNewNetworkOrder.build(sui, display: display(2_500_000_000, remetente.hex)) }
        // TON: TON para o destino, e USDT pela carteira jetton do dono com o valor e o destino do corpo.
        let carteira = try TONWallet(publicKey: key, version: .v4r2)
        let destinoTON = TONAddress(workchain: 0, hash: [UInt8](repeating: 0x55, count: 32))
        let ton = try TONTransfer(wallet: carteira, path: DefaultPaths.path(for: .ton), seqno: 3, validUntil: 1_764_000_600,
                                  messages: [TONOutgoingMessage(destination: destinoTON, amount: 1_000_000_000, bounce: false, body: nil)], deploy: false)
        _ = try ColdNewNetworkOrder.build(ton, display: display(1_000_000_000, destinoTON.raw))
        #expect(throws: ColdOrderError.displayMismatch) { try ColdNewNetworkOrder.build(ton, display: display(999_999_999, destinoTON.raw)) }
        #expect(throws: ColdOrderError.displayMismatch) { try ColdNewNetworkOrder.build(ton, display: display(1_000_000_000, carteira.address.raw)) }
        let corpo = try TONJetton.transferBody(queryID: 1, amount: 5_000_000, destination: destinoTON, responseDestination: carteira.address,
                                               forwardTON: TONJetton.forwardTON, comment: nil)
        let usdt = try TONTransfer(wallet: carteira, path: DefaultPaths.path(for: .ton), seqno: 3, validUntil: 1_764_000_600,
                                   messages: [TONOutgoingMessage(destination: try TONJetton.usdtWallet(owner: carteira.address),
                                                                 amount: TONJetton.attachedTON, bounce: true, body: corpo)], deploy: false)
        _ = try ColdNewNetworkOrder.build(usdt, display: display(5_000_000, destinoTON.raw))
        #expect(throws: ColdOrderError.displayMismatch) { try ColdNewNetworkOrder.build(usdt, display: display(TONJetton.attachedTON, destinoTON.raw)) }
        #expect(throws: ColdOrderError.displayMismatch) { try ColdNewNetworkOrder.build(usdt, display: display(5_000_000, carteira.address.raw)) }
        // Polkadot
        let origem = try #require(PolkadotAddress(accountID: key))
        let destinoDOT = try #require(PolkadotAddress(accountID: [UInt8](repeating: 0x66, count: 32)))
        let campos = PolkadotTransferFields(sender: origem, destination: destinoDOT, amount: 12_345_678_900, nonce: 1, blockNumber: 1_000,
                                            blockHash: [UInt8](repeating: 0x77, count: 32), specVersion: 1, transactionVersion: 1)
        let dot = PolkadotTransfer(fields: campos, path: DefaultPaths.path(for: .polkadot))
        _ = try ColdNewNetworkOrder.build(dot, display: display(12_345_678_900, destinoDOT.ss58))
        #expect(throws: ColdOrderError.displayMismatch) { try ColdNewNetworkOrder.build(dot, display: display(12_345_678_900, origem.ss58)) }
        #expect(throws: ColdOrderError.displayMismatch) { try ColdNewNetworkOrder.build(dot, display: display(1, destinoDOT.ss58)) }
    }

    @Test("Prazos das redes novas na fria: Aptos e TON 600 s, Polkadot 1.024 blocos; assinadas aqui, os de antes")
    func prazos() {
        #expect(AptosPlanner.validity(.coldDevice) == 600 && AptosPlanner.validity(.immediate) == AptosPlanner.validitySeconds)
        #expect(TONPlanner.validity(.coldDevice) == 600 && TONPlanner.validity(.immediate) == TONPlanner.validitySeconds)
        #expect(TONPlanner.longestValidity == 600)
        #expect(PolkadotRuntime.period(for: .coldDevice) == 1_024 && PolkadotRuntime.period(for: .immediate) == 256)
        #expect(PolkadotRuntime.coldEraPeriod <= 4_096)
    }
}
