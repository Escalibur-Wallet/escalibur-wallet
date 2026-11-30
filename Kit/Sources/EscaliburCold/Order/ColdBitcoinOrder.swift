import EscaliburChains
import EscaliburCore

/// O montador do pedido Bitcoin (PEDIDO-COMPLETO 1.2 e PEDIDO-FORMATO 4.1): a porta da logica de host do `btc.sign_tx` do
/// trezorlib sobre a transacao que o app ja montou e validou (`UTXOSignableTransaction` do `UTXOPlanner`). A abertura e o
/// `SignTx`; a tabela leva uma resposta para cada entrada e cada saida da transacao e, para cada transacao anterior
/// distinta, os metadados, as entradas e as saidas dela: no SegWit v0 o aparelho so confia no valor de uma entrada depois
/// de refazer o hash da anterior.
///
/// O montador nao decide nada que o dono nao reviu: destino, valor, troco e taxa saem da transacao do plano, e o troco
/// vai por caminho (o aparelho recalcula o endereco). Puro: sem rede, sem chave privada.
public enum ColdBitcoinOrder {
    /// `InputScriptType` e `OutputScriptType` da base.
    enum InputScript: UInt64 {
        case spendAddress = 0
        case spendWitness = 3
        case spendP2SHWitness = 4
        case spendTaproot = 5
    }

    enum OutputScript: UInt64 {
        case payToAddress = 0
        case payToWitness = 4
        case payToP2SHWitness = 5
    }

    /// Uma entrada, como o `TxInputType` do trezorlib.
    struct Input {
        let txid: UTXOTxID
        let vout: UInt32
        let sequence: UInt32
        let path: [UInt32]
        let script: InputScript
        let amount: UInt64
    }

    /// Uma saida: para um endereco, ou o troco por caminho.
    enum Output {
        case address(String, amount: UInt64)
        case change(path: [UInt32], amount: UInt64, script: OutputScript)
    }

    /// O teto da resposta guardada no aparelho (PEDIDO-FORMATO 4.1): `200 + 180 x entradas + 60 x saidas` < 8192.
    static func resultEstimate(inputs: Int, outputs: Int) -> Int { 200 + 180 * inputs + 60 * outputs }

    /// O maior resultado que o app aceita: a estimativa do formato com folga. A entrada legada (P2PKH, a do Dogecoin) leva o
    /// `scriptSig` inteiro (assinatura e chave, uns 107 B) no pedaco serializado alem da assinatura solta: 80 B a mais por
    /// entrada.
    static func resultCeiling(inputs: [Input], outputs: Int) -> Int {
        resultEstimate(inputs: inputs.count, outputs: outputs) + 200 + 80 * inputs.filter { $0.script == .spendAddress }.count
    }

    /// O nome da moeda no aparelho (`coin_name`): Bitcoin, Litecoin e Dogecoin, as tres da lista do firmware da Escalibur
    /// (PEDIDO-FORMATO 4, familia 01).
    static func coinName(_ chain: Chain) -> String? {
        ColdDevice.utxoCoin(chain)?.name
    }

    public static func build(_ transaction: UTXOSignableTransaction) throws -> ColdOrder {
        let chain = transaction.chain
        guard let coinName = coinName(chain) else { throw ColdOrderError.unsupported(chain.id) }
        let tx = transaction.unsigned
        guard let summary = transaction.summary else { throw ColdOrderError.unsupported("envio sem resumo") }
        guard transaction.previousTransactions.count == tx.inputs.count else {
            throw ColdOrderError.previousTransaction(tx.inputs[0].outpoint)
        }
        let inputs = tx.inputs.enumerated().map { index, input in
            let spend = transaction.spends[index]
            return Input(txid: input.outpoint.txid, vout: input.outpoint.vout, sequence: input.sequence, path: spend.path.components,
                         script: inputScript(spend.kind), amount: spend.value)
        }
        let changeScript = try summary.changePath.map { _ -> [UInt8] in
            guard let address = summary.changeAddress else { throw ColdOrderError.unsupported("troco sem endereco") }
            return try UTXOScript.scriptPubKey(for: address, chain: chain)
        }
        let outputs = try tx.outputs.enumerated().map { index, output -> Output in
            if let changeScript, let path = summary.changePath, output.scriptPubKey == changeScript {
                guard let purpose = path.components.first, purpose >= DerivationPath.hardenedOffset,
                      let kind = UTXOInputKind(purpose: purpose - DerivationPath.hardenedOffset)
                else { throw ColdOrderError.unsupported("troco fora do caminho da carteira") }
                return .change(path: path.components, amount: output.value, script: outputScript(kind))
            }
            guard let address = UTXOScript.address(for: output.scriptPubKey, chain: chain) else { throw ColdOrderError.outputWithoutAddress(index) }
            return .address(address, amount: output.value)
        }
        // Cada entrada precisa da sua anterior, que fecha com o outpoint e paga o valor da entrada.
        var previous: [UTXOTxID: UTXOTransaction] = [:]
        for (index, input) in inputs.enumerated() {
            guard let parsed = try? UTXOTransaction(parsing: transaction.previousTransactions[index]), parsed.txid == input.txid,
                  Int(input.vout) < parsed.outputs.count, parsed.outputs[Int(input.vout)].value == input.amount
            else { throw ColdOrderError.previousTransaction(tx.inputs[index].outpoint) }
            previous[input.txid] = parsed
        }
        return try build(coinName: coinName, chainID: chain.id, version: tx.version, lockTime: tx.lockTime, inputs: inputs, outputs: outputs,
                         previous: previous,
                         display: ColdOrderDisplay(amount: summary.amount, assetID: chain.id, destination: summary.destination, fee: summary.fee))
    }

    /// O pedido a partir das partes, como o `montar_btc` da referencia (tools/pedido_lib.py). Tambem para os vetores do
    /// PEDIDO-FORMATO, que sao de testnet.
    static func build(coinName: String, chainID: String, version: UInt32, lockTime: UInt32, inputs: [Input], outputs: [Output],
                      previous: [UTXOTxID: UTXOTransaction], display: ColdOrderDisplay) throws -> ColdOrder {
        guard resultEstimate(inputs: inputs.count, outputs: outputs.count) < 8192 else {
            throw ColdOrderError.tooLarge(bytes: resultEstimate(inputs: inputs.count, outputs: outputs.count))
        }
        var answers: [ColdOrderAnswer] = []
        func add(_ request: ColdBitcoinRequest, _ hash: [UInt8], _ index: Int, _ message: ColdWireMessage) {
            let key = ColdOrderKey.bitcoin(request: request, txHash: hash, index: UInt32(index))
            guard !answers.contains(where: { $0.key == key }) else { return }
            answers.append(ColdOrderAnswer(key: key, message: ColdOrderMessage(message)))
        }

        for (index, input) in inputs.enumerated() {
            add(.input, [], index, ColdWireMessage(.txAck) { w in w.bytes(1, nested { $0.bytes(2, txInput(input)) }) })
        }
        for (index, output) in outputs.enumerated() {
            add(.output, [], index, ColdWireMessage(.txAck) { w in w.bytes(1, nested { $0.bytes(5, txOutput(output)) }) })
        }
        // As anteriores (so Taproot dispensa: a assinatura BIP-341 cobre valores e scripts).
        if !inputs.allSatisfy({ $0.script == .spendTaproot }) {
            for txid in Set(inputs.map(\.txid)).sorted(by: { $0.bytes.reversed().lexicographicallyPrecedes($1.bytes.reversed()) }) {
                guard let prev = previous[txid] else {
                    throw ColdOrderError.previousTransaction(UTXOOutpoint(txid: txid, vout: inputs.first { $0.txid == txid }?.vout ?? 0))
                }
                let hash = Array(txid.bytes.reversed())
                add(.meta, hash, 0, ColdWireMessage(.txAck) { w in
                    w.bytes(1, nested {
                        $0.uint(1, UInt64(prev.version))
                        $0.uint(4, UInt64(prev.lockTime))
                        $0.uint(6, UInt64(prev.inputs.count))
                        $0.uint(7, UInt64(prev.outputs.count))
                        $0.uint(9, 0)
                    })
                })
                for (k, prevInput) in prev.inputs.enumerated() {
                    add(.input, hash, k, ColdWireMessage(.txAck) { w in
                        w.bytes(1, nested {
                            $0.bytes(2, nested {
                                $0.bytes(2, Array(prevInput.outpoint.txid.bytes.reversed()))
                                $0.uint(3, UInt64(prevInput.outpoint.vout))
                                $0.bytes(4, prevInput.scriptSig)
                                $0.uint(5, UInt64(prevInput.sequence))
                                // Os padroes que o trezorlib escreve (SPENDADDRESS e coinjoin_flags 0): mesmos bytes que ele.
                                $0.uint(6, 0)
                                $0.uint(20, 0)
                            })
                        })
                    })
                }
                for (k, prevOutput) in prev.outputs.enumerated() {
                    add(.output, hash, k, ColdWireMessage(.txAck) { w in
                        w.bytes(1, nested {
                            $0.bytes(3, nested {
                                $0.uint(1, prevOutput.value)
                                $0.bytes(2, prevOutput.scriptPubKey)
                            })
                        })
                    })
                }
            }
        }

        let opening = ColdWireMessage(.signTx) { w in
            w.uint(1, UInt64(outputs.count))
            w.uint(2, UInt64(inputs.count))
            w.string(3, coinName)
            w.uint(4, UInt64(version))
            w.uint(5, UInt64(lockTime))
            // amount_unit BITCOIN, decred_staking_ticket falso e serialize verdadeiro: os padroes que o trezorlib escreve.
            w.uint(11, 0)
            w.bool(12, false)
            w.bool(13, true)
        }
        // O resultado: a transacao assinada em pedacos e uma assinatura por entrada, com a moldura de cada TxRequest.
        // A faixa larga pega resultado fora de proporcao, nao a diferenca de um byte (a conferencia de verdade e a da
        // assinatura e da transacao).
        let order = ColdOrder(
            kind: .signTransaction, family: .bitcoin, chainID: chainID, opening: ColdOrderMessage(opening), answers: answers,
            display: display,
            expectedResult: ColdOrderExpectedResult(signatures: inputs.count,
                                                    bytes: (60 + inputs.count * 140)...resultCeiling(inputs: inputs, outputs: outputs.count))
        )
        guard order.contentBytes <= ColdOrderLimits.maximumBytes else { throw ColdOrderError.tooLarge(bytes: order.contentBytes) }
        return order
    }

    // MARK: Campos

    static func txInput(_ input: Input) -> [UInt8] {
        var w = ProtoWriter()
        w.repeatedUInt32(1, input.path)
        w.bytes(2, Array(input.txid.bytes.reversed()))
        w.uint(3, UInt64(input.vout))
        w.uint(5, UInt64(input.sequence))
        w.uint(6, input.script.rawValue)
        w.uint(8, input.amount)
        w.uint(20, 0)
        return w.bytes
    }

    static func txOutput(_ output: Output) -> [UInt8] {
        var w = ProtoWriter()
        switch output {
        case .address(let address, let amount):
            w.string(1, address)
            w.uint(3, amount)
            w.uint(4, OutputScript.payToAddress.rawValue)
        case .change(let path, let amount, let script):
            w.repeatedUInt32(2, path)
            w.uint(3, amount)
            w.uint(4, script.rawValue)
        }
        return w.bytes
    }

    static func inputScript(_ kind: UTXOInputKind) -> InputScript {
        switch kind {
        case .p2wpkh: return .spendWitness
        case .p2shP2wpkh: return .spendP2SHWitness
        case .p2pkh: return .spendAddress
        }
    }

    static func outputScript(_ kind: UTXOInputKind) -> OutputScript {
        switch kind {
        case .p2wpkh: return .payToWitness
        case .p2shP2wpkh: return .payToP2SHWitness
        case .p2pkh: return .payToAddress
        }
    }
}

/// Uma mensagem aninhada, escrita a parte.
func nested(_ build: (inout ProtoWriter) -> Void) -> [UInt8] {
    var w = ProtoWriter()
    build(&w)
    return w.bytes
}
