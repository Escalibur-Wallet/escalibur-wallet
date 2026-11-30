@testable import EscaliburChains
@testable import EscaliburCold
import EscaliburCore
import Foundation
import Testing

/// EIP-712 pela fria (PEDIDO-FORMATO 4.3, familia 03): o pedido do app, byte a byte, contra o vetor `eip712` do
/// PEDIDO-FORMATO (Permit do USDC) e contra o `montar_eip712` da referencia para a Order da CoW, e a conferencia da volta.
@Suite("Carteira fria: EIP-712 e a ordem da CoW")
struct ColdEIP712OrderTests {
    static let h = DerivationPathHardened.h
    static let caminho: [UInt32] = [h(44), h(60), h(0), 0, 0]
    static let mostra = ColdOrderDisplay(amount: 0, assetID: "ethereum", destination: "", fee: nil)

    /// O pacote da Order da CoW que o `montar_eip712` do tools/pedido_lib.py faz para esta ordem (USDC por WETH na
    /// Ethereum, m/44'/60'/0'/0/0, validTo 1800000000, appData 0xc4...c4, execucao parcial).
    static let vetorCoW = "4553435001020300000003e2001300000100002101d008ac8080800808bc808080080880808080080800080012054f726465721801020000560e01d1454950373132446f6d61696e01d20a0a0a02080412046e616d650a0d0a020804120776657273696f6e0a0f0a04080110201207636861696e49640a170a0208061211766572696679696e67436f6e7472616374020000eb0701d14f7264657201d20a0f0a020806120973656c6c546f6b656e0a0e0a0208061208627579546f6b656e0a0e0a020806120872656365697665720a120a0408011020120a73656c6c416d6f756e740a110a04080110201209627579416d6f756e740a0f0a0408011004120776616c6964546f0a0f0a04080310201207617070446174610a110a04080110201209666565416d6f756e740a0a0a02080412046b696e640a170a02080512117061727469616c6c7946696c6c61626c650a160a020804121073656c6c546f6b656e42616c616e63650a150a020804120f627579546f6b656e42616c616e63650200001e0a01d3000000000000000001d40a0f476e6f7369732050726f746f636f6c020000110a01d3000000000000000101d40a0276320200002f0a01d3000000000000000201d40a200000000000000000000000000000000000000000000000000000000000000001020000230a01d3000000000000000301d40a149008d19f58aabd9ed0d60971565aa8510560ab41020000230a01d3000000010000000001d40a14a0b86991c6218b36c1d19d4a2e9eb0ce3606eb48020000230a01d3000000010000000101d40a14c02aaa39b223fe8d0a0e5c4f27ead9083c756cc2020000230a01d3000000010000000201d40a149858effd232b4033e47d90003d41ec34ecaeda940200002f0a01d3000000010000000301d40a20000000000000000000000000000000000000000000000000000000003b9aca000200002f0a01d3000000010000000401d40a200000000000000000000000000000000000000000000000000429d069189e0000020000130a01d3000000010000000501d40a046b49d2000200002f0a01d3000000010000000601d40a20c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c40200002f0a01d3000000010000000701d40a200000000000000000000000000000000000000000000000000000000000000000020000130a01d3000000010000000801d40a0473656c6c020000100a01d3000000010000000901d40a0101020000140a01d3000000010000000a01d40a056572633230020000140a01d3000000010000000b01d40a056572633230f530f80d21c7f9fd850622a974b56a628435f3151983716a179d0e458d0c18d2"

    static func ordemCoW(receiver: String = "0x9858EfFD232B4033E47d90003D41EC34EcaEda94") throws -> CoWOrder {
        CoWOrder(chain: .ethereum, sellToken: try EVMAddress("0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"),
                 buyToken: try EVMAddress("0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2"), receiver: try EVMAddress(receiver),
                 sellAmount: BigUInt(1_000_000_000), buyAmount: BigUInt(300_000_000_000_000_000 as UInt64), validTo: 1_800_000_000,
                 appData: [UInt8](repeating: 0xC4, count: 32), partiallyFillable: true)
    }

    @Test("O Permit do vetor eip712 do PEDIDO-FORMATO sai byte a byte igual, com o mesmo pedido_id")
    func vetorDoFormato() throws {
        let dados = try EIP712TypedData(
            types: ["Permit": [.init(name: "owner", type: "address"), .init(name: "spender", type: "address"), .init(name: "value", type: "uint256"),
                               .init(name: "nonce", type: "uint256"), .init(name: "deadline", type: "uint256")]],
            primaryType: "Permit",
            domain: ["name": .string("USD Coin"), "version": .string("2"), "chainId": .number("1"),
                     "verifyingContract": .string("0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48")],
            message: ["owner": .string("0x73d0385f4d8e00c5e6504c6030f47bf6212736a8"), "spender": .string("0x574bbb36871ba6b78e27f4b4dcfb76ea0091880b"),
                      "value": .number("1000000"), "nonce": .number("0"), "deadline": .number("1800000000")]
        )
        let order = try ColdEIP712Order.build(path: Self.caminho, typedData: dados, chain: "ethereum", display: Self.mostra)
        #expect(order.kind == .signMessage && order.family == .eip712)
        let pacote = try ColdOrderWire.package(order)
        #expect(Hex.encode(pacote) == VetoresFormato.eip712.pacote)
        #expect(Hex.encode(ColdOrderWire.orderID(pacote)) == VetoresFormato.eip712.pedidoID)
    }

    @Test("A Order da CoW: o EIP-712 padrao completo (dominio Gnosis Protocol v2, GPv2Settlement, os 12 campos) igual ao da referencia")
    func ordemDaCoW() throws {
        let dados = try Self.ordemCoW().typedData()
        #expect(dados.domainName == "Gnosis Protocol" && dados.domainVersion == "v2")
        #expect(dados.domainVerifyingContract == CoWProtocol.settlement)
        #expect(try dados.encodeType("Order") == CoWProtocol.orderEncodedType)
        let order = try ColdEIP712Order.build(path: Self.caminho, typedData: dados, chain: "ethereum", display: Self.mostra)
        let pacote = try ColdOrderWire.package(order)
        #expect(Hex.encode(pacote) == Self.vetorCoW)
        // Dois tipos (dominio e Order) e uma folha por campo: 4 do dominio e 12 da ordem.
        #expect(order.answers.count == 2 + 4 + 12)
        #expect(order.answer(for: .typedValue([1, 9]))?.payload == [0x0A, 0x01, 0x01])
        // Com a passphrase: so o byte 7 muda.
        var comPassphrase = order
        comPassphrase.wallet = .passphrase
        #expect(try ColdOrderWire.package(comPassphrase)[7] == 0x01)
    }

    @Test("O cancelamento fora da cadeia (OrderCancellations, bytes[]): o tamanho da lista antes de cada UID")
    func cancelamento() throws {
        let uid1 = [UInt8](repeating: 1, count: 56)
        let uid2 = [UInt8](repeating: 2, count: 56)
        let dados = try CoWPlanner.cancellationTypedData(chain: .base, uids: [uid1, uid2])
        let order = try ColdEIP712Order.build(path: Self.caminho, typedData: dados, chain: "base", display: Self.mostra)
        #expect(order.answer(for: .typedValue([1, 0]))?.payload == [0x0A, 0x02, 0x00, 0x02])
        #expect(order.answer(for: .typedValue([1, 0, 0]))?.payload == [0x0A, 0x38] + uid1)
        #expect(order.answer(for: .typedValue([1, 0, 1]))?.payload == [0x0A, 0x38] + uid2)
        // O tipo do campo: lista dinamica de bytes.
        let tipo = try #require(order.answer(for: .typedStruct("OrderCancellations")))
        let membro = try ProtoReader(try #require(try ProtoReader(tipo.payload).bytes(1)))
        let campo = try ProtoReader(try #require(try membro.bytes(1)))
        #expect(try campo.uint(1) == 7 && campo.uint(2) == nil)
        #expect(try ProtoReader(try #require(try campo.bytes(3))).uint(1) == 3)
        #expect(try membro.string(2) == "orderUids")
    }

    @Test("Tipos que a base nao le nao viram pedido: lista de listas")
    func recusas() throws {
        let dados = try EIP712TypedData(
            types: ["Mail": [.init(name: "grid", type: "uint8[][]")]], primaryType: "Mail",
            domain: ["name": .string("x"), "chainId": .number("1")],
            message: ["grid": .array([.array([.number("1")])])]
        )
        #expect(throws: ColdOrderError.self) { try ColdEIP712Order.build(path: Self.caminho, typedData: dados, chain: "ethereum", display: Self.mostra) }
    }

    // MARK: Volta

    static func chave(_ n: UInt8) -> SecureBytes {
        let key = SecureBytes(capacity: 32)
        key.replaceAll(with: [UInt8](repeating: 0, count: 31) + [n])
        return key
    }

    static func mensagem(_ privada: SecureBytes) throws -> EIP712ValidatedMessage {
        let publica = try Secp256k1.publicKey(of: privada)
        let conta = try EVMAccount(path: DerivationPath(components: caminho), publicKey: publica)
        let agora = Date(timeIntervalSince1970: 1_800_000_000 - 7 * 24 * 3600)
        let ordem = CoWOrder(chain: .ethereum, sellToken: try EVMAddress("0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"),
                             buyToken: try EVMAddress("0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2"), receiver: conta.address,
                             sellAmount: BigUInt(1_000_000_000), buyAmount: BigUInt(300_000_000_000_000_000 as UInt64), validTo: 1_800_000_000,
                             appData: CoWAppData.limitOrder.hash, partiallyFillable: true)
        return try EIP712ValidatedMessage(ordem.typedData(), chain: .ethereum, account: conta,
                                          allowlist: [CoWPlanner.orderRule(chain: .ethereum, order: ordem, now: agora)])
    }

    static func resposta(_ assinatura: [UInt8], endereco: String) -> [ColdOrderMessage] {
        [ColdOrderMessage(ColdWireMessage(.ethereumTypedDataSignature) { w in
            w.bytes(1, assinatura)
            w.string(2, endereco)
        })]
    }

    @Test("A volta: a assinatura vale para o digesto do app com a chave da conta; outra chave, outro endereco ou v torto sao recusados")
    func volta() throws {
        let privada = Self.chave(3)
        let mensagem = try Self.mensagem(privada)
        let order = try ColdEIP712Order.build(mensagem, display: Self.mostra)
        let compacta = try Secp256k1.signRecoverable(digest: mensagem.digest, privateKey: privada)
        let assinatura = Array(compacta.compact) + [27 + compacta.recoveryID]
        let certa = Self.resposta(assinatura, endereco: mensagem.account.address.checksummed)
        #expect(order.expectedResult.bytes.contains(certa[0].payload.count))
        let assinada = try ColdOrderCheck.signedTransaction(mensagem, order: order, result: certa)
        #expect(assinada.raw == assinatura)

        let outra = try Secp256k1.signRecoverable(digest: mensagem.digest, privateKey: Self.chave(4))
        #expect(throws: ColdOrderError.signatureMismatch) {
            try ColdOrderCheck.signedTransaction(mensagem, order: order,
                                                 result: Self.resposta(Array(outra.compact) + [27 + outra.recoveryID], endereco: mensagem.account.address.checksummed))
        }
        #expect(throws: ColdOrderError.signatureMismatch) {
            try ColdOrderCheck.signedTransaction(mensagem, order: order, result: Self.resposta(assinatura, endereco: "0x9858EfFD232B4033E47d90003D41EC34EcaEda94"))
        }
        var torta = assinatura
        torta[64] = 1
        #expect(throws: ColdOrderError.self) { try ColdOrderCheck.signedTransaction(mensagem, order: order, result: Self.resposta(torta, endereco: mensagem.account.address.checksummed)) }
    }

    @Test("O host local do app responde cada pergunta de tipo e de valor pela chave, e a assinatura fecha o fluxo")
    func host() throws {
        let order = try ColdEIP712Order.build(path: Self.caminho, typedData: try Self.ordemCoW().typedData(), chain: "ethereum", display: Self.mostra)
        var host = ColdOrderHost(order: order)
        let tipo = ColdOrderMessage(ColdWireMessage(.ethereumTypedDataStructRequest) { $0.string(1, "Order") })
        guard case .reply(let r) = try host.handle(tipo) else { Issue.record("sem resposta"); return }
        #expect(r == order.answer(for: .typedStruct("Order")))
        let valor = ColdOrderMessage(ColdWireMessage(.ethereumTypedDataValueRequest) { $0.repeatedUInt32(1, [1, 3]) })
        guard case .reply(let v) = try host.handle(valor) else { Issue.record("sem resposta"); return }
        #expect(v == order.answer(for: .typedValue([1, 3])))
        let fora = ColdOrderMessage(ColdWireMessage(.ethereumTypedDataValueRequest) { $0.repeatedUInt32(1, [1, 40]) })
        #expect(throws: ColdOrderError.self) { _ = try host.handle(fora) }
        let fim = ColdOrderMessage(ColdWireMessage(.ethereumTypedDataSignature) { $0.bytes(1, [UInt8](repeating: 1, count: 65)) })
        #expect(try host.handle(fim) == .finished)
    }

    // MARK: Lote e lista "Para assinar"

    static func conta(_ n: UInt8) throws -> EVMAccount {
        try EVMAccount(path: DerivationPath(components: caminho), publicKey: try Secp256k1.publicKey(of: chave(n)))
    }

    /// Um lote de duas transacoes (nonces 5 e 6) e duas ordens da CoW, todas da conta da chave 3.
    static func loteDeTeste(receiverAlheio: Bool = false, nonces: (UInt64, UInt64) = (5, 6), conta contaDada: EVMAccount? = nil) throws -> ColdBatch.Plan {
        let conta = try contaDada ?? conta(3)
        let agora = Date(timeIntervalSince1970: 1_800_000_000 - 7 * 24 * 3600)
        let fee = EVMTransaction.Fee.eip1559(maxPriorityFeePerGas: 1_000_000_000, maxFeePerGas: 30_000_000_000)
        let usdc = try EVMAddress("0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48")
        // O approve exato de 3 USDC ao VaultRelayer, como o planejador monta (`ERC20.approve`).
        let approve = try EVMTransaction(chain: .ethereum, account: conta, nonce: nonces.0, fee: fee, gasLimit: 60_000, to: usdc, value: 0,
                                         data: ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: 3_000_000))
        let deposit = try EVMTransaction(chain: .ethereum, account: conta, nonce: nonces.1, fee: fee, gasLimit: 60_000,
                                         to: try EVMAddress("0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2"), value: 1, data: [0xD0, 0xE3, 0x0D, 0xB0])
        var ordens: [(order: CoWOrder, message: EIP712ValidatedMessage)] = []
        for (i, valor) in [UInt64(1_000_000), 2_000_000].enumerated() {
            let receiver = receiverAlheio && i == 1 ? try EVMAddress("0x9858EfFD232B4033E47d90003D41EC34EcaEda94") : conta.address
            let ordem = CoWOrder(chain: .ethereum, sellToken: usdc, buyToken: try EVMAddress("0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2"),
                                 receiver: receiver, sellAmount: BigUInt(valor), buyAmount: BigUInt(valor * 300), validTo: 1_800_000_000,
                                 appData: CoWAppData.limitOrder.hash, partiallyFillable: i == 0)
            // A mensagem validada do app (a de receiver alheio nao passaria na allowlist: aqui ela vem pela da propria ordem).
            let regra = EIP712Rule(chain: .ethereum, verifyingContract: CoWProtocol.settlement, primaryType: "Order",
                                   encodedType: CoWProtocol.orderEncodedType, domainName: nil, domainVersion: nil) { _, _ in }
            let mensagem = try EIP712ValidatedMessage(ordem.typedData(), chain: .ethereum, account: conta,
                                                      allowlist: receiverAlheio ? [regra] : [CoWPlanner.orderRule(chain: .ethereum, order: ordem, now: agora)])
            ordens.append((ordem, mensagem))
        }
        return ColdBatch.Plan(chain: .ethereum, account: conta, wallet: .standard, transactions: [approve, deposit], orders: ordens)
    }


    /// A volta que um aparelho honesto da: as assinaturas da chave `n` sobre o digesto de cada item.
    static func voltaDoLote(_ plano: ColdBatch.Plan, id: [UInt8], chave n: UInt8 = 3, tirar: Int? = nil, situacao: UInt8 = 7) throws -> [UInt8] {
        var itens: [[UInt8]] = []
        for tx in plano.transactions {
            let s = try Secp256k1.signRecoverable(digest: tx.signingDigest, privateKey: chave(n))
            itens.append([0x01, s.recoveryID] + s.compact)
        }
        for item in plano.orders {
            let s = try Secp256k1.signRecoverable(digest: item.message.digest, privateKey: chave(n))
            itens.append([0x02] + s.compact + [27 + s.recoveryID])
        }
        if let tirar { itens.remove(at: tirar) }
        let corpo = Array("ESCL".utf8) + [1, situacao] + UInt16(tirar == nil ? itens.count : itens.count + 1).bigEndianByteArray + id + itens.flatMap { $0 }
        return corpo + Hash.sha256(corpo)
    }

    @Test("Lote v2 (lote.md): cabecalho ESCP 02 tipo 03, o registro 10, um 11 por transacao (pacote v1 inteiro) e um 12 de 197 B por ordem")
    func lotePacote() throws {
        #expect(!ColdBatch.available)
        let plano = try Self.loteDeTeste()
        let pacote = try ColdBatch.package(plano)
        #expect(Array(pacote.prefix(4)) == Array("ESCP".utf8) && pacote[4] == 2 && pacote[5] == 3 && pacote[6] == 0 && pacote[7] == 0)
        #expect(Int(pacote[8]) << 24 | Int(pacote[9]) << 16 | Int(pacote[10]) << 8 | Int(pacote[11]) == pacote.count)
        #expect(Int(pacote[12]) << 8 | Int(pacote[13]) == 1 + 4)
        #expect(Array(pacote.suffix(32)) == Hash.sha256(Array(pacote.dropLast(32))))
        // Registro 10: chainId 1, o caminho m/44'/60'/0'/0/0 e 4 itens.
        var p = 16
        func registro() -> (UInt8, [UInt8]) {
            let tipo = pacote[p]
            let n = Int(pacote[p + 1]) << 16 | Int(pacote[p + 2]) << 8 | Int(pacote[p + 3])
            defer { p += 4 + n }
            return (tipo, Array(pacote[(p + 4)..<(p + 4 + n)]))
        }
        let (t10, c10) = registro()
        #expect(t10 == 0x10 && c10 == UInt64(1).bigEndianByteArray + Self.caminho.flatMap(\.bigEndianByteArray) + [0, 4])
        for tx in plano.transactions {
            let (t, c) = registro()
            #expect(t == 0x11)
            let lido = try ColdOrderWire.read(c)
            #expect(lido.family == 0x02 && lido.kind == 1 && c[7] == 0x00)
            #expect(try ProtoReader(lido.opening.payload).bytes(2) == ColdEVMOrder.bigEndian(BigUInt(tx.nonce)))
        }
        for item in plano.orders {
            let (t, c) = registro()
            let compacta = try ColdBatch.compact(item.order)
            #expect(t == 0x12 && c.count == ColdBatch.compactOrderSize && c == compacta)
            #expect(Array(c[40..<60]) == plano.account.address.bytes)
            #expect(c[192] == 0x00 && c[194] == 0x00 && c[195] == 0x00 && c[196] == 0x00)
        }
        #expect(p == pacote.count - 32)
        // A compacta, campo a campo.
        let c = try ColdBatch.compact(plano.orders[0].order)
        #expect(Array(c[60..<92]) == [UInt8](repeating: 0, count: 29) + [0x0F, 0x42, 0x40])
        #expect(Array(c[124..<128]) == UInt32(1_800_000_000).bigEndianByteArray && Array(c[128..<160]) == CoWAppData.limitOrder.hash)
        #expect(c[192] == 0x00 && c[193] == 0x01)
        // Com a passphrase: o byte 7 do lote e de cada pacote v1 dentro dele.
        let comPassphrase = ColdBatch.Plan(chain: .ethereum, account: plano.account, wallet: .passphrase, transactions: plano.transactions,
                                           orders: plano.orders)
        #expect(try ColdBatch.package(comPassphrase)[7] == 0x01)
    }

    @Test("Lote: ordem fora do padrao (receiver alheio), nonce fora de sequencia ou acima do teto: nao monta; token fora da lista do aparelho monta")
    func loteRecusas() throws {
        #expect(throws: ColdBatch.Refusal.orderNotBatchable(1)) {
            try ColdBatch.package(try Self.loteDeTeste(receiverAlheio: true))
        }
        let plano = try Self.loteDeTeste()
        // Token fora da lista do aparelho entra no lote (o aparelho avisa, nunca recusa: decisao do dono, 27/11/2026).
        #expect(try ColdBatch.package(plano).count > 0)
        #expect(throws: ColdBatch.Refusal.transactionOutOfShape) {
            try ColdBatch.package(try Self.loteDeTeste(nonces: (5, 7)))
        }
        let vazio = ColdBatch.Plan(chain: .ethereum, account: plano.account, wallet: .standard, transactions: [], orders: [])
        #expect(throws: ColdBatch.Refusal.empty) { try ColdBatch.package(vazio) }
        let demais = ColdBatch.Plan(chain: .ethereum, account: plano.account, wallet: .standard, transactions: [],
                                    orders: Array(repeating: plano.orders[0], count: ColdBatch.maximumOrders + 1))
        #expect(throws: ColdBatch.Refusal.tooMany) { try ColdBatch.package(demais) }
        // A regra do padrao, campo a campo.
        let dono = plano.account.address
        #expect(ColdBatch.batchable(plano.orders[0].order, owner: dono))
        let outroApp = CoWOrder(chain: .ethereum, sellToken: plano.orders[0].order.sellToken, buyToken: plano.orders[0].order.buyToken,
                                receiver: dono, sellAmount: 1, buyAmount: 1, validTo: 1_800_000_000, appData: [UInt8](repeating: 1, count: 32),
                                partiallyFillable: false)
        #expect(!ColdBatch.batchable(outroApp, owner: dono))
    }

    @Test("Volta do lote: tudo ou nada. Todas do dono sobre o digesto do app: sai tudo; faltou uma, uma de outra chave, outro lote ou recusa: nada")
    func loteVolta() throws {
        let plano = try Self.loteDeTeste()
        let pacote = try ColdBatch.package(plano)
        let id = ColdOrderWire.orderID(pacote)
        let certas = try ColdBatch.signed(try Self.voltaDoLote(plano, id: id), batchID: id, plan: plano)
        #expect(certas.count == 4)
        // As transacoes saem prontas para a rede, e as ordens como a assinatura r || s || v que a CoW recebe.
        let deNovo = try ColdBatch.signed(try Self.voltaDoLote(plano, id: id), batchID: id, plan: plano)
        #expect(deNovo.map(\.raw) == certas.map(\.raw))
        #expect(certas[2].raw.count == 65 && (certas[2].raw[64] == 27 || certas[2].raw[64] == 28))

        // Faltou a terceira (o numero diz 4, vieram 3).
        #expect(throws: ColdBatch.Refusal.incomplete) { try ColdBatch.signed(try Self.voltaDoLote(plano, id: id, tirar: 2), batchID: id, plan: plano) }
        // Assinadas por outra chave: a chave recuperada nao e a do dono.
        #expect(throws: ColdBatch.Refusal.incomplete) { try ColdBatch.signed(try Self.voltaDoLote(plano, id: id, chave: 4), batchID: id, plan: plano) }
        // De outro lote.
        let outro = [UInt8](repeating: 9, count: 32)
        #expect(throws: ColdBatch.Refusal.incomplete) { try ColdBatch.signed(try Self.voltaDoLote(plano, id: outro), batchID: id, plan: plano) }
        // Um byte trocado: o SHA-256 do fim nao fecha.
        var torta = try Self.voltaDoLote(plano, id: id)
        torta[50] ^= 1
        #expect(throws: ColdBatch.Refusal.incomplete) { try ColdBatch.signed(torta, batchID: id, plan: plano) }
        // Uma assinatura de ordem trocada por outra valida, mas de outro item: o digesto nao e o do app para esse item.
        var trocada = try Self.voltaDoLote(plano, id: id)
        let a = 40 + 2 * 66, b = 40 + 3 * 66
        let primeira = Array(trocada[a..<(a + 66)])
        trocada.replaceSubrange(a..<(a + 66), with: trocada[b..<(b + 66)])
        trocada.replaceSubrange(b..<(b + 66), with: primeira)
        trocada.replaceSubrange((trocada.count - 32)..., with: Hash.sha256(Array(trocada.dropLast(32))))
        #expect(throws: ColdBatch.Refusal.incomplete) { try ColdBatch.signed(trocada, batchID: id, plan: plano) }
        // Recusado no aparelho.
        #expect(throws: ColdBatch.Refusal.declined) { try ColdBatch.signed(try Self.voltaDoLote(plano, id: id, situacao: 8), batchID: id, plan: plano) }
    }

    @Test("A lista Para assinar: uma carteira e uma rede, sem valor zero nem par igual, com teto, e a soma por token vendido")
    func listaParaAssinar() throws {
        let carteira = UUID()
        var seguinte: UInt64 = 1
        func ordem(_ vende: String, _ valor: UInt64, carteira: UUID = carteira, rede: String = "ethereum") -> ColdSigningQueue.Entry {
            seguinte += 1
            return ColdSigningQueue.Entry(walletID: carteira, chainID: rede, sellAssetID: vende, buyAssetID: "weth", amountIn: BigUInt(valor),
                                          minimumOut: BigUInt(seguinte), validFor: 3600)
        }
        var lista = ColdSigningQueue()
        try lista.add(ordem("usdc", 100))
        try lista.add(ordem("usdc", 50))
        try lista.add(ordem("dai", 7))
        #expect(lista.sellTotals == ["usdc": BigUInt(150), "dai": BigUInt(7)])
        #expect(throws: ColdSigningQueue.Refusal.otherWalletOrChain) { try lista.add(ordem("usdc", 1, rede: "base")) }
        #expect(throws: ColdSigningQueue.Refusal.otherWalletOrChain) { try lista.add(ordem("usdc", 1, carteira: UUID())) }
        #expect(throws: ColdSigningQueue.Refusal.zeroAmount) { try lista.add(ordem("usdc", 0)) }
        #expect(throws: ColdSigningQueue.Refusal.sameAsset) { try lista.add(ordem("weth", 1)) }
        // A mesma ordem de novo daria o mesmo UID na CoW.
        let repetida = lista.entries[0]
        #expect(throws: ColdSigningQueue.Refusal.duplicate) {
            try lista.add(ColdSigningQueue.Entry(walletID: carteira, chainID: "ethereum", sellAssetID: repetida.sellAssetID, buyAssetID: repetida.buyAssetID,
                                                 amountIn: repetida.amountIn, minimumOut: repetida.minimumOut, validFor: repetida.validFor))
        }
        let primeira = lista.entries[0].id
        lista.remove(primeira)
        #expect(lista.sellTotals["usdc"] == BigUInt(50))
        #expect(ColdSigningQueue.maximumEntries == 64 && ColdSigningQueue.maximumEntries == ColdBatch.maximumOrders)
        for _ in lista.entries.count..<ColdSigningQueue.maximumEntries { try lista.add(ordem("usdc", 1)) }
        #expect(lista.entries.count == 64)
        #expect(throws: ColdSigningQueue.Refusal.full) { try lista.add(ordem("usdc", 1)) }
        let lida = try JSONDecoder().decode(ColdSigningQueue.self, from: try JSONEncoder().encode(lista))
        #expect(lida == lista)
    }

    // MARK: Renovacao e envio parcial do lote

    @Test("A ordem da lista leva o refazer quando vencer e a vencida que refaz; a lista gravada antes desses campos abre sem eles")
    func listaComRenovacao() throws {
        let carteira = UUID()
        let refeita = ColdSigningQueue.Entry(walletID: carteira, chainID: "base", sellAssetID: "usdc", buyAssetID: "weth", amountIn: 10, minimumOut: 3,
                                             validFor: 7 * 86_400, renewOnExpiry: true, replacesRenewal: "0xabc")
        var lista = ColdSigningQueue()
        try lista.add(refeita)
        let lida = try JSONDecoder().decode(ColdSigningQueue.self, from: try JSONEncoder().encode(lista))
        #expect(lida.entries[0].renewOnExpiry && lida.entries[0].replacesRenewal == "0xabc")
        // A mesma vencida refeita duas vezes nao entra.
        #expect(throws: ColdSigningQueue.Refusal.duplicate) {
            try lista.add(ColdSigningQueue.Entry(walletID: carteira, chainID: "base", sellAssetID: "usdc", buyAssetID: "weth", amountIn: 10,
                                                 minimumOut: 3, validFor: 7 * 86_400, renewOnExpiry: true, replacesRenewal: "0xabc"))
        }
        let antiga = #"{"entries":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","walletID":"6F9619FF-8B86-D011-B42D-00C04FC964FE","chainID":"base","sellAssetID":"usdc","buyAssetID":"weth","amountIn":"10","minimumOut":"3","validFor":3600,"addedAt":0}]}"#
        let velha = try JSONDecoder().decode(ColdSigningQueue.self, from: Data(antiga.utf8))
        #expect(velha.entries.count == 1 && !velha.entries[0].renewOnExpiry && velha.entries[0].replacesRenewal == nil)
    }

    @Test("Envio parcial do lote: a CoW recusa a segunda, as outras seguem; ficam na lista as recusadas, com o motivo")
    func envioParcial() {
        var relatorio = ColdBatchSendReport(count: 4)
        let r684 = relatorio.record(0, .sent)
        #expect(r684)
        let r363 = relatorio.record(1, .refused("Saldo insuficiente"))
        #expect(r363)
        let r377 = relatorio.record(2, .sent)
        #expect(r377)
        let r93 = relatorio.record(3, .refused("Saldo insuficiente"))
        #expect(r93)
        #expect(relatorio.sent == 2 && relatorio.refused == 2 && relatorio.uncertain == 0 && relatorio.notTried == 0)
        #expect(!relatorio.allSent && relatorio.keptInList == [1, 3] && relatorio.reasons == ["Saldo insuficiente"])
    }

    @Test("Envio parcial do lote: sem resposta certa, para ali; a incerta sai da lista (pode estar na CoW) e as que faltam ficam")
    func envioIncerto() {
        var relatorio = ColdBatchSendReport(count: 4)
        let r684 = relatorio.record(0, .sent)
        #expect(r684)
        let r265 = relatorio.record(1, .uncertain(nil))
        #expect(!r265)
        #expect(relatorio.sent == 1 && relatorio.uncertain == 1 && relatorio.notTried == 2)
        #expect(relatorio.keptInList == [2, 3] && relatorio.reasons.isEmpty)
        var tudo = ColdBatchSendReport(count: 2)
        tudo.record(0, .sent)
        tudo.record(1, .sent)
        #expect(tudo.allSent && tudo.keptInList.isEmpty)
        var curto = ColdBatchSendReport(count: 1)
        let foraDaLista = curto.record(5, .sent)
        #expect(!foraDaLista && curto.notTried == 1)
    }

    // MARK: O que o aparelho derruba no lote, evitado antes

    static func tx(_ data: [UInt8], to: String = "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48", value: BigUInt = 0, nonce: UInt64 = 5) throws -> EVMTransaction {
        try EVMTransaction(chain: .ethereum, account: try conta(3), nonce: nonce, fee: .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 2), gasLimit: 60_000,
                           to: try EVMAddress(to), value: value, data: data)
    }

    @Test("Transacoes do lote: so o approve exato e com limite a spender conhecido (token da lista ou nao), o embrulho com valor e a troca dos routers")
    func loteTransacoes() throws {
        let relayer = CoWProtocol.vaultRelayer
        #expect(ColdBatch.batchable(try Self.tx(ERC20.approve(spender: relayer, amount: 3_000_000)), chain: .ethereum))
        // approve(0x0, 0): o de um montador quebrado. Recusado (spender desconhecido e valor zero).
        #expect(!ColdBatch.batchable(try Self.tx([0x09, 0x5E, 0xA7, 0xB3] + [UInt8](repeating: 0, count: 64)), chain: .ethereum))
        #expect(!ColdBatch.batchable(try Self.tx(ERC20.approve(spender: relayer, amount: 0)), chain: .ethereum))
        // Sem limite: o maximo, 2^255, 2^64 - 1 e mais que 10^15 USDC inteiros.
        for amount in [BigUInt.power(of: 2, 256) - 1, BigUInt.power(of: 2, 255), BigUInt.power(of: 2, 64) - 1, BigUInt.power(of: 10, 21) + 1] {
            #expect(!ColdBatch.batchable(try Self.tx(ERC20.approve(spender: relayer, amount: amount)), chain: .ethereum), "\(amount)")
        }
        #expect(ColdBatch.batchable(try Self.tx(ERC20.approve(spender: relayer, amount: BigUInt.power(of: 10, 21))), chain: .ethereum))
        // Spender que o lote nao conhece (um agregador): recusa. Token fora da lista do aparelho: entra, com o aviso dele.
        let velora = try EVMAddress("0x6A000F20005980200259B80c5102003040001068")
        #expect(!ColdBatch.batchable(try Self.tx(ERC20.approve(spender: velora, amount: 1)), chain: .ethereum))
        #expect(ColdBatch.batchable(try Self.tx(ERC20.approve(spender: relayer, amount: 1), to: "0x1f9840a85d5aF5bf1D1762F925BDADdC4201F984"), chain: .ethereum))
        // Embrulho: com valor, no WETH da rede.
        let weth = "0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2"
        #expect(ColdBatch.batchable(try Self.tx([0xD0, 0xE3, 0x0D, 0xB0], to: weth, value: 1), chain: .ethereum))
        #expect(!ColdBatch.batchable(try Self.tx([0xD0, 0xE3, 0x0D, 0xB0], to: weth, value: 0), chain: .ethereum))
        // Outra chamada qualquer.
        #expect(!ColdBatch.batchable(try Self.tx([0xA9, 0x05, 0x9C, 0xBB] + [UInt8](repeating: 0, count: 64)), chain: .ethereum))
        // O lote com uma dessas nao monta, e duas ordens iguais tambem nao.
        let base = try Self.loteDeTeste()
        let ruim = ColdBatch.Plan(chain: .ethereum, account: base.account, wallet: .standard,
                                  transactions: [try Self.tx([0x09, 0x5E, 0xA7, 0xB3] + [UInt8](repeating: 0, count: 64))], orders: base.orders)
        #expect(throws: ColdBatch.Refusal.transactionNotBatchable(0)) { try ColdBatch.package(ruim) }
        let iguais = ColdBatch.Plan(chain: .ethereum, account: base.account, wallet: .standard, transactions: [], orders: [base.orders[0], base.orders[0]])
        #expect(throws: ColdBatch.Refusal.duplicateOrders) { try ColdBatch.package(iguais) }
        // A lista do aparelho: a copia do firmware.
        #expect(ColdBatch.deviceKnows(try EVMAddress("0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"), chainID: 1))
        #expect(!ColdBatch.deviceKnows(try EVMAddress("0x1f9840a85d5aF5bf1D1762F925BDADdC4201F984"), chainID: 1))
        #expect(ColdBatch.deviceTokens.values.reduce(0) { $0 + $1.count } == 24)
    }
}
