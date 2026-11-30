import EscaliburChains
import EscaliburCore

/// O montador do pedido Cardano (PEDIDO-FORMATO 4.5, familia 08): a porta do `cardano.sign_tx` do trezorlib sobre o envio
/// de ADA que o planejador do app ja validou (`CardanoTransfer`, era Conway, `{0: entradas, 1: saidas, 2: taxa, 3: ttl}`).
///
/// O aparelho nao recebe os bytes do corpo: recebe os campos, serializa ele mesmo e assina o BLAKE2b-256 do que serializou.
/// Por isso o montador so aceita o corpo que o aparelho reconstroi byte a byte igual ao do app: so ADA, saidas no formato
/// legado `[endereco, lovelace]`, a ordem das entradas do app, os conjuntos com a tag 258 como o app escreve, e nada alem
/// (sem certificado, saque, metadados, mint ou datum). O resto e recusado antes de qualquer toque. A prova e a conferencia
/// da volta (`ColdOrderCheck`): o hash do corpo que o aparelho devolve tem de ser o do app, e a testemunha tem de valer para
/// ele com a chave guardada da conta.
///
/// A sequencia e a do trezorlib: cada entrada, cada saida, o pedido de testemunha da chave de pagamento e os dois
/// `CardanoTxHostAck` (o primeiro pede o hash do corpo, o segundo fecha). Sempre com a derivacao ICARUS (CIP-3), a do app.
/// O troco vai pelos caminhos (`address_parameters`, endereco base de pagamento 0/0 e stake 2/0 da mesma conta): o
/// aparelho calcula o endereco sozinho e o reconhece como da carteira, e o dono so confere o destino.
public enum ColdCardanoOrder {
    /// Rede principal (`PROTOCOL_MAGICS["mainnet"]` e `NETWORK_IDS["mainnet"]` do trezorlib).
    static let protocolMagic: UInt64 = 764_824_073
    static let networkID: UInt64 = 1
    /// `CardanoTxSigningMode.ORDINARY_TRANSACTION`, `CardanoDerivationType.ICARUS`, `CardanoAddressType.BASE`.
    static let ordinaryTransaction: UInt64 = 0
    static let icarus: UInt64 = 1
    static let baseAddress: UInt64 = 0
    /// `CardanoTxWitnessType.SHELLEY_WITNESS`.
    static let shelleyWitness: UInt64 = 1

    public static func build(_ transfer: CardanoTransfer, display: ColdOrderDisplay) throws -> ColdOrder {
        let unsupported = ColdOrderError.unsupported(Chain.cardano.id)
        let body = transfer.body
        let path = transfer.path.components
        let h = DerivationPath.hardened
        guard path.count == 5, path[0] == h(1852), path[1] == h(1815), path[2] >= DerivationPath.hardenedOffset, path[3] == 0, path[4] == 0,
              transfer.publicKey.count == 32
        else { throw unsupported }
        let staking = Array(path.prefix(3)) + [2, 0]
        guard !body.inputs.isEmpty, (1...2).contains(body.outputs.count) else { throw unsupported }

        // O que a espera mostra e a primeira saida (o destino) e a taxa: a mesma do corpo.
        let recipient = body.outputs[0]
        guard case .success(let shown) = CardanoAddress.parse(display.destination), shown.bytes == recipient.address,
              display.amount == BigUInt(recipient.lovelace), display.fee == BigUInt(body.fee)
        else { throw ColdOrderError.displayMismatch }
        // O troco, se houver, e o endereco base desta conta, na rede principal, pago pela chave da conta: o aparelho
        // deriva o mesmo endereco pelos caminhos (a parte de stake ele confere sozinho, e um corpo com outra cai no hash).
        if body.outputs.count == 2 {
            let change = body.outputs[1].address
            guard change.count == 57, change[0] == 0x01, Array(change[1..<29]) == CardanoAddress.keyHash(transfer.publicKey) else {
                throw unsupported
            }
        }

        let opening = ColdWireMessage(.cardanoSignTxInit) { w in
            w.uint(1, ordinaryTransaction)
            w.uint(2, protocolMagic)
            w.uint(3, networkID)
            w.uint(4, UInt64(body.inputs.count))
            w.uint(5, UInt64(body.outputs.count))
            w.uint(6, body.fee)
            w.uint(7, body.ttl)
            w.uint(8, 0)
            w.uint(9, 0)
            w.bool(10, false)
            w.uint(12, 1)
            w.uint(13, 0)
            w.uint(14, icarus)
            w.bool(15, false)
            w.uint(17, 0)
            w.uint(18, 0)
            w.bool(19, false)
            w.uint(21, 0)
            w.bool(22, false)
            w.bool(23, body.taggedSets)
        }
        var sequence: [ColdWireMessage] = []
        for input in body.inputs {
            guard input.transactionID.count == 32 else { throw unsupported }
            sequence.append(ColdWireMessage(.cardanoTxInput) { w in
                w.bytes(1, input.transactionID)
                w.uint(2, UInt64(input.index))
            })
        }
        for (index, output) in body.outputs.enumerated() {
            sequence.append(ColdWireMessage(.cardanoTxOutput) { w in
                if index == 0 {
                    w.string(1, display.destination)
                } else {
                    w.bytes(2, nested { p in
                        p.uint(1, baseAddress)
                        p.repeatedUInt32(2, path)
                        p.repeatedUInt32(3, staking)
                    })
                }
                w.uint(3, output.lovelace)
                w.uint(4, 0)
                // ARRAY_LEGACY e os tamanhos zero: os padroes que o trezorlib escreve.
                w.uint(6, 0)
                w.uint(7, 0)
                w.uint(8, 0)
            })
        }
        sequence.append(ColdWireMessage(.cardanoTxWitnessRequest) { $0.repeatedUInt32(1, path) })
        sequence.append(ColdWireMessage(.cardanoTxHostAck))
        sequence.append(ColdWireMessage(.cardanoTxHostAck))
        let answers = sequence.enumerated().map { ColdOrderAnswer(key: .sequence(UInt16($0.offset)), message: ColdOrderMessage($0.element)) }

        // O resultado: a testemunha (tipo, chave de 32 B, assinatura de 64 B), o hash do corpo (32 B) e o fim (vazio).
        let order = ColdOrder(kind: .signTransaction, family: .cardano, chainID: Chain.cardano.id, opening: ColdOrderMessage(opening),
                              answers: answers, display: display, expectedResult: ColdOrderExpectedResult(signatures: 1, bytes: 130...150))
        guard order.contentBytes <= ColdOrderLimits.maximumBytes else { throw ColdOrderError.tooLarge(bytes: order.contentBytes) }
        return order
    }
}
