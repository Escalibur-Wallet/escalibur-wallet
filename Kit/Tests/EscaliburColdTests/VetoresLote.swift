@testable import EscaliburChains
@testable import EscaliburCold
@testable import EscaliburKeys
import EscaliburCore
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing

/// O vetor do lote v2 gerado pelo aparelho (firmware-limite, `revisoes/ordem-limite-cold/vetor-lote-aparelho.txt`, 27/11/2026):
/// frase de teste "all" x 12, m/44'/60'/0'/0/0 = 0x73d0385F4d8E00C5e6504C6030F47BF6212736A8, Ethereum; approve de 3 USDC ao
/// VaultRelayer (nonce 5) e deposit de 1 wei no WETH (nonce 6), gas 60.000 e 1/30 gwei; duas Orders USDC por WETH de 1 e
/// 2 USDC, validTo 1800000000, appData da Escalibur. O aparelho assinou e devolveu o ESCL.
///
/// A unica diferenca do pacote do app: o `to` de cada transacao (campo 6 do `EthereumSignTxEIP1559`, dentro do pacote v1
/// do registro 11). O app escreve o endereco em minusculas (como o vetor `eth` do PEDIDO-FORMATO e o trezorlib com o
/// endereco que recebe); o vetor do aparelho veio com o checksum (EIP-55). O aparelho le os dois iguais, mas os bytes, o
/// hash de cada pacote v1 e o id do lote mudam. Todo o resto e igual byte a byte (o teste confere campo a campo).
@Suite("Carteira fria: vetor do lote v2 gerado pelo aparelho")
struct VetoresLoteTests {
    static func conta() throws -> EVMAccount {
        let eth = try #require(try AccountDeriver.derive(try ColdOrderEmulatorTests.segredo(), chains: [.ethereum]).accounts.first)
        return try EVMAccount(path: eth.path, publicKey: eth.publicKey)
    }

    static func plano() throws -> ColdBatch.Plan {
        try ColdEIP712OrderTests.loteDeTeste(conta: try conta())
    }

    @Test("A conta do vetor e a da frase de teste: 0x73d0385F4d8E00C5e6504C6030F47BF6212736A8")
    func conta() throws {
        #expect(try Self.conta().address == (try EVMAddress("0x73d0385F4d8E00C5e6504C6030F47BF6212736A8")))
    }

    @Test("O pacote do app e o do aparelho: iguais campo a campo, menos o texto do `to` (minusculas no app, checksum no aparelho)")
    func pacote() throws {
        let app = try ColdBatch.package(try Self.plano())
        let aparelho = [UInt8](hex: VetoresLote.pacote)!
        #expect(app.count == 861 && aparelho.count == 861)
        let a = Self.registros(app), b = Self.registros(aparelho)
        #expect(Array(app.prefix(16)) == Array(aparelho.prefix(16)))
        #expect(a.count == b.count && a.count == 5)
        for (x, y) in zip(a, b) {
            #expect(x.type == y.type)
            if x.type == 0x11 {
                let lx = try ColdOrderWire.read(x.content), ly = try ColdOrderWire.read(y.content)
                #expect(lx.kind == ly.kind && lx.family == ly.family && lx.answers.count == ly.answers.count)
                let fx = try ProtoReader(lx.opening.payload), fy = try ProtoReader(ly.opening.payload)
                for field: UInt32 in [1, 2, 3, 4, 5, 7, 8, 9, 10] {
                    #expect(fx.fields[field] == fy.fields[field], "campo \(field)")
                }
                // O campo 6, o `to`: o mesmo endereco, em caixa diferente.
                let tx = try #require(try fx.string(6)), ty = try #require(try fy.string(6))
                #expect(tx.lowercased() == ty.lowercased())
                #expect(tx == tx.lowercased() && ty != ty.lowercased())
            } else {
                #expect(x.content == y.content, "registro \(x.type)")
            }
        }
    }

    @Test("O app aceita o ESCL do aparelho: 4 itens, cada assinatura recupera a conta sobre o digesto do app; outro id, nao")
    func escl() throws {
        let plano = try Self.plano()
        let id = ColdOrderWire.orderID([UInt8](hex: VetoresLote.pacote)!)
        let volta = [UInt8](hex: VetoresLote.escl)!
        #expect(volta.count == 336)
        let assinadas = try ColdBatch.signed(volta, batchID: id, plan: plano)
        #expect(assinadas.count == 4)
        #expect(assinadas[2].raw.count == 65 && assinadas[3].raw.count == 65)
        // As duas transacoes saem prontas para a rede, assinadas pela conta.
        #expect(assinadas[0].raw.first == 0x02 && assinadas[1].raw.first == 0x02)
        #expect(throws: ColdBatch.Refusal.incomplete) { try ColdBatch.signed(volta, batchID: [UInt8](repeating: 0, count: 32), plan: plano) }
    }

    // MARK: Um toque so

    @Test("O anuncio do lote: Features campo 201 (escalibur_batch); so a versao 2 liga o toque unico; sem o campo, uma a uma")
    func anuncio() throws {
        func features(_ batch: UInt64?) throws -> ColdFeatures {
            var w = ProtoWriter()
            w.uint(2, 2); w.uint(3, 13); w.uint(4, 1)
            w.string(200, "0.1.0")
            w.uint(201, batch)
            return try ColdFeatures(ProtoReader(w.bytes))
        }
        let sem = try features(nil), dois = try features(2), um = try features(1), tres = try features(3)
        #expect(sem.escaliburBatch == nil && !ColdBatch.supported(by: sem.escaliburBatch))
        #expect(dois.escaliburBatch == 2 && ColdBatch.supported(by: dois.escaliburBatch))
        #expect(!ColdBatch.supported(by: um.escaliburBatch) && !ColdBatch.supported(by: tres.escaliburBatch))
    }

    @Test("A volta do lote pela camera: o ESCL do aparelho sai como lote (forma e id conferidos); de outro lote, invalido")
    func esclPelaCamera() throws {
        let id = ColdOrderWire.orderID([UInt8](hex: VetoresLote.pacote)!)
        let skR = GeradorQuadrosQR.semente("skR lote")
        var leitor = ColdQRReturn(privateKey: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: skR), orderID: id)
        let saida = try GeradorQuadrosQR.gerar(pkR: leitor.publicKey, skE: GeradorQuadrosQR.semente("skE lote"), pedidoID: id,
                                               escr: [UInt8](hex: VetoresLote.escl)!)
        var fim: ColdQRReturn.Event?
        for quadro in saida.quadros { fim = leitor.read(quadro) }
        guard case .finished(.batch(let bytes))? = fim else { Issue.record("\(String(describing: fim))"); return }
        let assinadas = try ColdBatch.signed(bytes, batchID: id, plan: try Self.plano())
        #expect(assinadas.count == 4)

        // Recusado no aparelho: so o cabecalho, situacao 08.
        var recusa = Array("ESCL".utf8) + [1, 8, 0, 0] + id
        recusa += Hash.sha256(recusa)
        var outro = ColdQRReturn(privateKey: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: skR), orderID: id)
        let quadros = try GeradorQuadrosQR.gerar(pkR: outro.publicKey, skE: GeradorQuadrosQR.semente("skE recusa"), pedidoID: id, escr: recusa).quadros
        var r: ColdQRReturn.Event?
        for quadro in quadros { r = outro.read(quadro) }
        #expect(r == .finished(.declined))
    }

    @Test("O lote do plano da lista: as transacoes e as ordens separadas, e as assinaturas de volta na ordem do plano")
    func ordemDoPlano() throws {
        let lote = try Self.plano()
        // O plano junto das ordens da lista: [approve, ordem 1, deposit, ordem 2].
        let junto = SigningPlan(walletID: UUID(), chain: .ethereum, review: PlanReview(kind: .limitOrder, title: "", lines: []),
                                transactions: [lote.transactions[0], lote.orders[0].message, lote.transactions[1], lote.orders[1].message])
        let doPlano = try #require(ColdBatch.Plan(junto, account: lote.account, wallet: .standard))
        #expect(doPlano.transactions.map(\.nonce) == [5, 6] && doPlano.orders.count == 2)
        let p1 = try ColdBatch.package(doPlano)
        let p2 = try ColdBatch.package(lote)
        #expect(p1 == p2)
        let id = ColdOrderWire.orderID([UInt8](hex: VetoresLote.pacote)!)
        let assinadas = try ColdBatch.signed([UInt8](hex: VetoresLote.escl)!, batchID: id, plan: doPlano)
        let naOrdem = try ColdBatch.inPlanOrder(assinadas, plan: junto)
        #expect(naOrdem.map(\.raw) == [assinadas[0].raw, assinadas[2].raw, assinadas[1].raw, assinadas[3].raw])
        #expect(throws: ColdBatch.Refusal.self) { try ColdBatch.inPlanOrder(Array(assinadas.prefix(3)), plan: junto) }
        // A ordem refeita da mensagem e a mesma (o digesto confere); comprar o nativo (0xEeee) o aparelho conhece.
        #expect(CoWOrder(validated: lote.orders[0].message) == lote.orders[0].order)
        #expect(ColdBatch.deviceKnows(CoWProtocol.buyNativeToken, chainID: 1) && !ColdBatch.deviceKnows(CoWProtocol.buyNativeToken, chainID: 10))
    }

    struct Registro { let type: UInt8; let content: [UInt8] }

    static func registros(_ p: [UInt8]) -> [Registro] {
        var out: [Registro] = []
        var i = 16
        while i < p.count - 32 {
            let n = Int(p[i + 1]) << 16 | Int(p[i + 2]) << 8 | Int(p[i + 3])
            out.append(Registro(type: p[i], content: Array(p[(i + 4)..<(i + 4 + n)])))
            i += 4 + n
        }
        return out
    }

    @Test("O teto do lote cabe no pacote: 64 Orders compactas diferentes e 8 transacoes abaixo de 16 KB")
    func tetoCabe() throws {
        let base = try ColdEIP712OrderTests.loteDeTeste()
        let conta = base.account
        let fee = EVMTransaction.Fee.eip1559(maxPriorityFeePerGas: 1_000_000_000, maxFeePerGas: 30_000_000_000)
        let usdc = try EVMAddress("0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48")
        let weth = try EVMAddress("0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2")
        let oito = try (0..<UInt64(8)).map { n in
            try EVMTransaction(chain: .ethereum, account: conta, nonce: 5 + n, fee: fee, gasLimit: 60_000, to: usdc, value: 0,
                               data: ERC20.approve(spender: CoWProtocol.vaultRelayer, amount: BigUInt(1_000_000 * (n + 1))))
        }
        let agora = Date(timeIntervalSince1970: 1_800_000_000 - 7 * 24 * 3600)
        let ordens: [(order: CoWOrder, message: EIP712ValidatedMessage)] = try (0..<UInt64(ColdBatch.maximumOrders)).map { n in
            let ordem = CoWOrder(chain: .ethereum, sellToken: usdc, buyToken: weth, receiver: conta.address, sellAmount: BigUInt(1_000_000 + n),
                                 buyAmount: BigUInt(300_000_000 + n), validTo: 1_800_000_000, appData: CoWAppData.limitOrder.hash, partiallyFillable: true)
            return (ordem, try EIP712ValidatedMessage(ordem.typedData(), chain: .ethereum, account: conta,
                                                      allowlist: [CoWPlanner.orderRule(chain: .ethereum, order: ordem, now: agora)]))
        }
        let plano = ColdBatch.Plan(chain: .ethereum, account: conta, wallet: .standard, transactions: oito, orders: ordens)
        let pacote = try ColdBatch.package(plano)
        #expect(pacote.count < 16 * 1024)
    }
}

enum VetoresLote {
    /// 861 bytes, do aparelho.
    static let pacote = "45534350020300000000035d000500001000001e00000000000000018000002c8000003c8000000000000000000000000004110000d84553435001010200000000d800010000010000a401c408ac8080800808bc80808008088080808008080008001201051a0506fc23ac0022043b9aca002a02ea60322a3078413062383639393163363231386233366331643139443461326539456230634533363036654234383a004244095ea7b3000000000000000000000000c92e8bdf79f0507f65a392b0ab4667716bfe011000000000000000000000000000000000000000000000000000000000002dc6c0484450015addf981249a90d6e17e5d29b2687f177e8c75da57ede4e69a0c365f2b3970fd11000099455343500101020000000099000100000100006501c408ac8080800808bc80808008088080808008080008001201061a0506fc23ac0022043b9aca002a02ea60322a3078433032616141333962323233464538443041306535433446323765414439303833433735364363323a01014204d0e30db04804500184cfaafcd1711f4b630bec70c49117da6892d60e7747bb4b9b131e824a2bfe05120000c5a0b86991c6218b36c1d19d4a2e9eb0ce3606eb48c02aaa39b223fe8d0a0e5c4f27ead9083c756cc273d0385f4d8e00c5e6504c6030f47bf6212736a800000000000000000000000000000000000000000000000000000000000f42400000000000000000000000000000000000000000000000000000000011e1a3006b49d200c4bc024729643c016b25d21dd603367a17923f53d92d06dccf492ac0929d6eb600000000000000000000000000000000000000000000000000000000000000000001000000120000c5a0b86991c6218b36c1d19d4a2e9eb0ce3606eb48c02aaa39b223fe8d0a0e5c4f27ead9083c756cc273d0385f4d8e00c5e6504c6030f47bf6212736a800000000000000000000000000000000000000000000000000000000001e84800000000000000000000000000000000000000000000000000000000023c346006b49d200c4bc024729643c016b25d21dd603367a17923f53d92d06dccf492ac0929d6eb600000000000000000000000000000000000000000000000000000000000000000000000000067f79600a0f807c98704df56b3380c69f05e7ff54e83fc9e9839bcfa66a0f6e"
    /// 336 bytes: 40 de cabecalho, 4 x 66 dos itens e 32 do SHA-256, do aparelho.
    static let escl = "4553434c01070004067f79600a0f807c98704df56b3380c69f05e7ff54e83fc9e9839bcfa66a0f6e01010f9fc8e2717ae1e69eb8724147a38c4d03232718118b0b05a0db28ee39f4631053de5844246c066c9211ed302bf20b0c849b43218c8dbef8739cc94cb67eff5a0100b3216f6727b2c577f32935862741b4bb08d61eb8698894cb803037318a79d20622166210c62f3dcf75412f3c30b16ab7720fa89c4050af7b238bd522a0a4f2db02293c690fa3283fc3d854ddef9ee045027ad02e92b84b6fe19271344cc1beee7a0292a5d66f626653f46d41af07dde1b666b982ec5a1edb3b967c73830aad17531c0216a476b3bf37dac40157f07ad1e7dd23f223ce99eebd9c5f2314c7c96fb2418d02f3b5fe88b93a6d069e7f9eca229b931fb5ea4de1d8ae17c31ccd9aff082e6d1c1335ac2813d32c130a5120b94624a0cfed65fccf56dbef5dae6c51fc0cb17c4e"
}
