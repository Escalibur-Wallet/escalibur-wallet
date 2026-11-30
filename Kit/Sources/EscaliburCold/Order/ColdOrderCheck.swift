import EscaliburChains
import EscaliburCore

/// A conferencia do que volta no toque 2, antes de qualquer transmissao (PEDIDO-COMPLETO 7.4 e o pedido do dono: "nunca
/// transmitir algo diferente do que foi revisto").
///
/// O app nunca transmite os bytes do aparelho. Ele pega so as assinaturas, confere cada uma contra o digesto que ele
/// mesmo calculou da transacao do plano e contra a chave publica guardada da conta (o `assemble` de cada rede faz as
/// duas coisas), e monta a transacao ele mesmo. No Bitcoin, a transacao que o aparelho serializou tem de ser, byte a
/// byte, essa mesma: se nao for, o aparelho assinou outra coisa, e nada sai.
public enum ColdOrderCheck {
    /// As transacoes assinadas, prontas para a rede, na ordem do plano. `results`: o resultado de cada pedido, na
    /// mesma ordem de `ColdOrderBuilder.build(plan)`.
    public static func signedTransactions(plan: SigningPlan, orders: [ColdOrder], results: [[ColdOrderMessage]]) throws -> [SignedTransaction] {
        guard orders.count == plan.transactions.count, results.count == orders.count else {
            throw ColdOrderError.malformedResult("pedidos e resultados nao batem")
        }
        return try zip(plan.transactions, zip(orders, results)).map { transaction, pair in
            try signedTransaction(transaction, order: pair.0, result: pair.1)
        }
    }

    public static func signedTransaction(_ transaction: any SignableTransaction, order: ColdOrder, result: [ColdOrderMessage]) throws -> SignedTransaction {
        // Tamanho antes de ler qualquer campo (PEDIDO 7.4, conferencia 2).
        let bytes = result.reduce(0) { $0 + $1.payload.count }
        guard order.expectedResult.bytes.contains(bytes) else {
            throw ColdOrderError.malformedResult("resultado de \(bytes) B, fora de \(order.expectedResult.bytes)")
        }
        switch (order.family, transaction) {
        case (.bitcoin, let utxo as UTXOSignableTransaction):
            return try bitcoin(utxo, order: order, result: result)
        case (.evm, let evm as EVMTransaction):
            return try evmTransaction(evm, result: result)
        case (.solana, let solana as SolanaTransaction):
            return try solanaTransaction(solana, result: result)
        case (.tron, let tron as TronTransaction):
            return try tronTransaction(tron, result: result)
        case (.xrp, let xrp as XRPLTransaction):
            return try xrpTransaction(xrp, result: result)
        case (.stellar, let stellar as StellarTransaction):
            return try stellarTransaction(stellar, result: result)
        case (.cardano, let cardano as CardanoTransfer):
            return try cardanoTransaction(cardano, result: result)
        case (.eip712, let message as EIP712ValidatedMessage):
            return try typedData(message, result: result)
        case (.near, let tx as NEARTransfer): return try ColdNewNetworkOrder.signed(tx, family: .near, result: result)
        case (.aptos, let tx as AptosTransfer): return try ColdNewNetworkOrder.signed(tx, family: .aptos, result: result)
        case (.sui, let tx as SuiTransfer): return try ColdNewNetworkOrder.signed(tx, family: .sui, result: result)
        case (.ton, let tx as TONTransfer): return try ColdNewNetworkOrder.signed(tx, family: .ton, result: result)
        case (.polkadot, let tx as PolkadotTransfer): return try ColdNewNetworkOrder.signed(tx, family: .polkadot, result: result)
        default:
            throw ColdOrderError.unsupported(order.chainID)
        }
    }

    // MARK: Bitcoin

    static func bitcoin(_ tx: UTXOSignableTransaction, order: ColdOrder, result: [ColdOrderMessage]) throws -> SignedTransaction {
        var signatures = [[UInt8]?](repeating: nil, count: tx.unsigned.inputs.count)
        var serialized: [UInt8] = []
        for message in result {
            guard message.type == ColdMessageType.txRequest.rawValue else {
                throw ColdOrderError.unexpectedResult(ColdDevice.messageName(message.type))
            }
            guard let part = try ProtoReader(message.payload).bytes(3) else { continue }
            let s = try ProtoReader(part)
            if let piece = try s.bytes(3) { serialized += piece }
            if let index = try s.uint32(1) {
                guard Int(index) < signatures.count, signatures[Int(index)] == nil, let signature = try s.bytes(2) else {
                    throw ColdOrderError.malformedResult("assinatura \(index)")
                }
                signatures[Int(index)] = signature
            } else if try s.bytes(2) != nil {
                throw ColdOrderError.malformedResult("assinatura sem indice")
            }
        }
        let produced = try signatures.map { signature -> ProducedSignature in
            guard let signature else { throw ColdOrderError.malformedResult("falta assinatura") }
            return ProducedSignature(bytes: signature)
        }
        // DER estrito, S baixo e a verificacao contra o digesto do app e a chave esperada de cada entrada.
        let signed: SignedTransaction
        do {
            signed = try tx.assemble(with: produced)
        } catch {
            throw ColdOrderError.signatureMismatch
        }
        guard Hash.constantTimeEqual(signed.raw, serialized) else { throw ColdOrderError.transactionMismatch }
        return signed
    }

    // MARK: EVM

    static func evmTransaction(_ tx: EVMTransaction, result: [ColdOrderMessage]) throws -> SignedTransaction {
        guard result.count == 1, let message = result.first else { throw ColdOrderError.malformedResult("\(result.count) mensagens") }
        guard message.type == ColdMessageType.ethereumTxRequest.rawValue else {
            throw ColdOrderError.unexpectedResult(ColdDevice.messageName(message.type))
        }
        let r = try ProtoReader(message.payload)
        guard let v = try r.uint32(2), let sigR = try r.bytes(3), let sigS = try r.bytes(4), sigR.count <= 32, sigS.count <= 32 else {
            throw ColdOrderError.malformedResult("assinatura EVM")
        }
        guard let recoveryID = recoveryID(v: UInt64(v), fee: tx.fee, chainID: tx.chainID) else {
            throw ColdOrderError.malformedResult("v \(v)")
        }
        let padded = [UInt8](repeating: 0, count: 32 - sigR.count) + sigR + [UInt8](repeating: 0, count: 32 - sigS.count) + sigS
        do {
            // Recupera a chave do digesto que o app calculou e exige a chave guardada da conta.
            return try tx.assemble(with: [ProducedSignature(bytes: padded, recoveryID: recoveryID)])
        } catch {
            throw ColdOrderError.signatureMismatch
        }
    }

    // MARK: Solana

    /// A assinatura Ed25519 sobre a mensagem que o app montou, com a chave guardada da conta (o `assemble` confere).
    static func solanaTransaction(_ tx: SolanaTransaction, result: [ColdOrderMessage]) throws -> SignedTransaction {
        guard result.count == 1, let message = result.first else { throw ColdOrderError.malformedResult("\(result.count) mensagens") }
        guard message.type == ColdMessageType.solanaTxSignature.rawValue else {
            throw ColdOrderError.unexpectedResult(ColdDevice.messageName(message.type))
        }
        guard let signature = try ProtoReader(message.payload).bytes(1), signature.count == 64 else {
            throw ColdOrderError.malformedResult("assinatura Solana")
        }
        do {
            return try tx.assemble(with: [ProducedSignature(bytes: signature)])
        } catch {
            throw ColdOrderError.signatureMismatch
        }
    }

    // MARK: Tron

    /// A assinatura de 65 bytes (r, s, v com v = 27 + id) sobre o SHA-256 do raw que o APP montou: o `assemble` recupera a
    /// chave e exige a guardada da conta. O aparelho serializou o raw a partir dos campos; se tivesse saido outro raw, a
    /// assinatura seria de outro digesto e a chave recuperada seria outra.
    static func tronTransaction(_ tx: TronTransaction, result: [ColdOrderMessage]) throws -> SignedTransaction {
        guard result.count == 1, let message = result.first else { throw ColdOrderError.malformedResult("\(result.count) mensagens") }
        guard message.type == ColdMessageType.tronSignature.rawValue else {
            throw ColdOrderError.unexpectedResult(ColdDevice.messageName(message.type))
        }
        guard let signature = try ProtoReader(message.payload).bytes(1), signature.count == 65, (27...30).contains(signature[64]) else {
            throw ColdOrderError.malformedResult("assinatura Tron")
        }
        do {
            return try tx.assemble(with: [ProducedSignature(bytes: Array(signature.prefix(64)), recoveryID: signature[64] - 27)])
        } catch {
            throw ColdOrderError.signatureMismatch
        }
    }

    // MARK: XRP Ledger

    /// A assinatura DER sobre o digesto que o APP calculou, com a chave guardada da conta (o `assemble` confere DER estrito
    /// e S baixo), e a transacao que o aparelho serializou tem de ser, byte a byte, a que o app monta com essa assinatura.
    static func xrpTransaction(_ tx: XRPLTransaction, result: [ColdOrderMessage]) throws -> SignedTransaction {
        guard result.count == 1, let message = result.first else { throw ColdOrderError.malformedResult("\(result.count) mensagens") }
        guard message.type == ColdMessageType.rippleSignedTx.rawValue else {
            throw ColdOrderError.unexpectedResult(ColdDevice.messageName(message.type))
        }
        let r = try ProtoReader(message.payload)
        guard let signature = try r.bytes(1), (8...72).contains(signature.count), let serialized = try r.bytes(2) else {
            throw ColdOrderError.malformedResult("assinatura XRP")
        }
        let signed: SignedTransaction
        do {
            signed = try tx.assemble(with: [ProducedSignature(bytes: signature)])
        } catch {
            throw ColdOrderError.signatureMismatch
        }
        guard Hash.constantTimeEqual(signed.raw, serialized) else { throw ColdOrderError.transactionMismatch }
        return signed
    }

    // MARK: Stellar

    /// A chave que o aparelho diz ter usado tem de ser a da conta, e a assinatura Ed25519 vale para o hash que o APP
    /// calculou (com a passphrase da rede compilada); o `assemble` confere de novo e recusa transacao vencida.
    ///
    /// Vencida e outra coisa que assinatura errada: o `assemble` so chega a conferir o prazo depois de a assinatura valer, e
    /// o dono ve "o prazo venceu, monte de novo", nao o alarme de aparelho que assinou outra coisa (revisao da passphrase,
    /// rodada 2, B-B1).
    static func stellarTransaction(_ tx: StellarTransaction, result: [ColdOrderMessage]) throws -> SignedTransaction {
        guard result.count == 1, let message = result.first else { throw ColdOrderError.malformedResult("\(result.count) mensagens") }
        guard message.type == ColdMessageType.stellarSignedTx.rawValue else {
            throw ColdOrderError.unexpectedResult(ColdDevice.messageName(message.type))
        }
        let r = try ProtoReader(message.payload)
        guard let key = try r.bytes(1), key.count == 32, let signature = try r.bytes(2), signature.count == 64 else {
            throw ColdOrderError.malformedResult("assinatura Stellar")
        }
        guard Hash.constantTimeEqual(key, tx.signer.publicKey) else { throw ColdOrderError.signatureMismatch }
        do {
            return try tx.assemble(with: [ProducedSignature(bytes: signature)])
        } catch SigningError.expired {
            throw ColdOrderError.expired
        } catch {
            throw ColdOrderError.signatureMismatch
        }
    }

    // MARK: Cardano

    /// A testemunha Shelley da chave de pagamento da conta, sobre o hash do corpo que o APP calculou. O aparelho devolve
    /// tambem o hash do corpo que ele serializou: tem de ser, byte a byte, o do app (senao ele assinou outro corpo). O
    /// `assemble` confere a assinatura de novo e monta a transacao.
    static func cardanoTransaction(_ tx: CardanoTransfer, result: [ColdOrderMessage]) throws -> SignedTransaction {
        let types = result.map(\.type)
        guard types == [ColdMessageType.cardanoTxWitnessResponse.rawValue, ColdMessageType.cardanoTxBodyHash.rawValue,
                        ColdMessageType.cardanoSignTxFinished.rawValue]
        else {
            if let odd = result.first(where: { ![316, 318, 319].contains($0.type) }) {
                throw ColdOrderError.unexpectedResult(ColdDevice.messageName(odd.type))
            }
            throw ColdOrderError.malformedResult("\(result.count) mensagens Cardano")
        }
        let witness = try ProtoReader(result[0].payload)
        guard try witness.uint(1) == ColdCardanoOrder.shelleyWitness, let key = try witness.bytes(2), key.count == 32,
              let signature = try witness.bytes(3), signature.count == 64, try witness.bytes(4) == nil
        else { throw ColdOrderError.malformedResult("testemunha Cardano") }
        guard let hash = try ProtoReader(result[1].payload).bytes(1), hash.count == 32, result[2].payload.isEmpty else {
            throw ColdOrderError.malformedResult("hash do corpo Cardano")
        }
        guard Hash.constantTimeEqual(hash, tx.body.hash) else { throw ColdOrderError.transactionMismatch }
        guard Hash.constantTimeEqual(key, tx.publicKey) else { throw ColdOrderError.signatureMismatch }
        do {
            return try tx.assemble(with: [ProducedSignature(bytes: signature)])
        } catch {
            throw ColdOrderError.signatureMismatch
        }
    }

    // MARK: EIP-712

    /// A assinatura `r || s || v` (v = 27 ou 28) sobre o digesto que o APP calculou dos dados tipados validados, com a chave
    /// guardada da conta: o `assemble` recupera a chave e exige a da conta. O endereco que o aparelho diz ter usado tambem
    /// tem de ser o da conta.
    static func typedData(_ message: EIP712ValidatedMessage, result: [ColdOrderMessage]) throws -> SignedTransaction {
        guard result.count == 1, let reply = result.first else { throw ColdOrderError.malformedResult("\(result.count) mensagens") }
        guard reply.type == ColdMessageType.ethereumTypedDataSignature.rawValue else {
            throw ColdOrderError.unexpectedResult(ColdDevice.messageName(reply.type))
        }
        let r = try ProtoReader(reply.payload)
        guard let signature = try r.bytes(1), signature.count == 65, signature[64] == 27 || signature[64] == 28,
              let address = try r.string(2)
        else { throw ColdOrderError.malformedResult("assinatura EIP-712") }
        guard (try? EVMAddress(address)) == message.account.address else { throw ColdOrderError.signatureMismatch }
        do {
            return try message.assemble(with: [ProducedSignature(bytes: Array(signature.prefix(64)), recoveryID: signature[64] - 27)])
        } catch {
            throw ColdOrderError.signatureMismatch
        }
    }

    /// O id de recuperacao a partir do `signature_v` da base: 0 ou 1 no EIP-1559; no legado, 35 + 2 x chainId + id, ou so o
    /// id quando o chainId nao cabe (o `_MAX_CHAIN_ID` do firmware).
    static func recoveryID(v: UInt64, fee: EVMTransaction.Fee, chainID: UInt64) -> UInt8? {
        switch fee {
        case .eip1559:
            return v <= 1 ? UInt8(v) : nil
        case .legacy:
            let maximumChainID: UInt64 = (0xFFFF_FFFF - 36) / 2
            if chainID > maximumChainID { return v <= 1 ? UInt8(v) : nil }
            let base = 35 + 2 * chainID
            return v == base || v == base + 1 ? UInt8(v - base) : nil
        }
    }
}
