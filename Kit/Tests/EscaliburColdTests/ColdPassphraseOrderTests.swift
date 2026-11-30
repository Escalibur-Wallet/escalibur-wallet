@testable import EscaliburChains
@testable import EscaliburCold
import EscaliburCore
import Foundation
import Testing

/// A carteira com passphrase pela fria (PEDIDO-FORMATO 7, item 6): o pedido diz qual carteira do aparelho assina (byte 7,
/// 00 ou 01) e nada mais. A passphrase nunca vai no pedido: o aparelho a pede na tela dele, entre a revisao e o deslizar,
/// e confere contra as chaves publicas que guardou ao liga-la (firmware `apps/pedido/formato.py`, `passphrase_keys.py`).
@Suite("Carteira fria: carteira com passphrase")
struct ColdPassphraseOrderTests {
    static let h = DerivationPathHardened.h
    static let gerador = [UInt8](hex: "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")!

    static func eth() throws -> ColdOrder {
        let mostra = ColdOrderDisplay(amount: 0, assetID: "ethereum", destination: "", fee: 0)
        return try ColdEVMOrder.build(path: [h(44), h(60), h(0), 0, 100], nonce: 0, fee: .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 0x14),
                                      gasLimit: 0x14, to: "0x1d1c328764a41bda0492b66baa30c4a339ff85ef", value: 0xA, data: [], chainID: 1,
                                      chain: "ethereum", display: mostra)
    }

    @Test("O byte 7 do pacote e a carteira: 00 por padrao (o vetor eth), 01 com a passphrase; o hash fecha nos dois")
    func byteDaCarteira() throws {
        var order = try Self.eth()
        #expect(order.wallet == .standard)
        let padrao = try ColdOrderWire.package(order)
        #expect(Hex.encode(padrao) == VetoresFormato.eth.pacote)
        #expect(padrao[7] == 0x00)

        order.wallet = .passphrase
        let comPassphrase = try ColdOrderWire.package(order)
        #expect(comPassphrase[7] == 0x01)
        #expect(comPassphrase.count == padrao.count)
        // So o byte 7 e o hash mudam: o resto do pedido e o mesmo.
        let corpo = comPassphrase.count - 32
        for i in 0..<corpo where i != 7 { #expect(comPassphrase[i] == padrao[i], "byte \(i)") }
        #expect(Array(comPassphrase.suffix(32)) == Hash.sha256(Array(comPassphrase.prefix(corpo))))
        #expect(ColdOrderWire.orderID(comPassphrase) != ColdOrderWire.orderID(padrao))
        // O pacote lido de volta e o mesmo pedido.
        let lido = try ColdOrderWire.read(comPassphrase)
        #expect(lido.opening == order.opening && lido.family == 0x02)
        // Byte de carteira fora de 00 e 01 nao sai daqui (o aparelho recusaria como Malformado).
        #expect(throws: ColdOrderError.self) {
            try ColdOrderWire.package(kind: 1, family: 2, wallet: 2, opening: order.opening, answers: [])
        }
    }

    @Test("O plano vira pedidos com a carteira das contas, em todos eles (a troca com permissao leva dois)")
    func planoLevaACarteira() throws {
        let conta = try EVMAccount(path: DerivationPath(components: [Self.h(44), Self.h(60), Self.h(0), 0, 0]), publicKey: Self.gerador)
        let para = try EVMAddress("0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed")
        let fee = EVMTransaction.Fee.eip1559(maxPriorityFeePerGas: 100_000_000, maxFeePerGas: 2_000_000_000)
        let um = try EVMTransaction(chain: .base, account: conta, nonce: 7, fee: fee, gasLimit: 21_000, to: para, value: 1, data: [])
        let dois = try EVMTransaction(chain: .base, account: conta, nonce: 8, fee: fee, gasLimit: 21_000, to: para, value: 2, data: [])
        let plano = SigningPlan(walletID: UUID(), chain: .base, review: PlanReview(kind: .send, title: "", lines: []), transactions: [um, dois])

        let padrao = try ColdOrderBuilder.build(plano)
        #expect(padrao.count == 2 && padrao.allSatisfy { $0.wallet == .standard })
        let comPassphrase = try ColdOrderBuilder.build(plano, wallet: .passphrase)
        #expect(comPassphrase.count == 2 && comPassphrase.allSatisfy { $0.wallet == .passphrase })
        for (a, b) in zip(padrao, comPassphrase) {
            #expect(a.opening == b.opening && a.answers == b.answers)
            #expect(try ColdOrderWire.package(b)[7] == 0x01)
        }
    }

    @Test("As contas lidas com a passphrase ligada pedem a carteira 01; sem a informacao, a 00")
    func contasDizemACarteira() {
        #expect(ColdAccounts(accounts: [], rootFingerprint: nil, passphrase: true).orderWallet == .passphrase)
        #expect(ColdAccounts(accounts: [], rootFingerprint: nil, passphrase: false).orderWallet == .standard)
        #expect(ColdAccounts(accounts: [], rootFingerprint: nil).orderWallet == .standard)
    }

    @Test("O aparelho que recusa a carteira do pedido responde ComPassphrase, e o app le o motivo")
    func recusaComPassphrase() throws {
        let id = [UInt8](repeating: 7, count: 32)
        let estado = ColdWireMessage(.escaliburPedidoEstado) {
            $0.bytes(1, id)
            $0.uint(2, ColdOrderWire.Situation.invalid.rawValue)
            $0.uint(4, ColdOrderWire.Reason.withPassphrase.rawValue)
        }
        let lido = try ColdOrderWire.State(try estado.reader(), orderID: id)
        #expect(ColdDevice.delivery(lido) == .invalid(.withPassphrase))
    }

    @Test("Nada do pedido leva a passphrase: nem a sessao, nem o pacote (que so tem a abertura e as respostas)")
    func semPassphraseNoFio() throws {
        var order = try Self.eth()
        order.wallet = .passphrase
        let lido = try ColdOrderWire.read(try ColdOrderWire.package(order))
        #expect(lido.answers.isEmpty)
        #expect(lido.opening.type == ColdMessageType.ethereumSignTxEIP1559.rawValue)
        // A sessao nunca escreve o campo 1 (a passphrase do host), que o firmware da Escalibur recusa ate vazio.
        let sessao = try ProtoReader(ColdRequests.createSession(passphraseOnDevice: false, deriveCardano: true).payload)
        #expect(sessao.fields[1] == nil)
    }
}
