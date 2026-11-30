import EscaliburChains
import EscaliburCore

/// O pedido das redes de envio novas pela fria (PEDIDO-FORMATO.md, "Redes novas pela fria", 27/11/2026): NEAR (09), Aptos
/// (0A), Sui (0B), TON (0C) e Polkadot Asset Hub (0D). Em todas, tipo 01 so, a abertura sozinha (`address_n` e os bytes da
/// transacao nativa em `serialized_tx`, os mesmos que o Kit monta e assina na quente) e tabela vazia; a volta e uma
/// mensagem so com a assinatura Ed25519 de 64 bytes, que o app confere com a chave da conta sobre o digesto que ELE calculou
/// e junta aos mesmos bytes (`assemble` de cada rede). O aparelho le os bytes, mostra e recusa o que nao for o envio da
/// carteira.
public enum ColdNewNetworkOrder {
    /// O resultado: a mensagem de assinatura (campo 1, 64 bytes), uns 66 bytes.
    static let expected = ColdOrderExpectedResult(signatures: 1, bytes: 66...68)

    static func order(_ family: ColdOrder.Family, type: ColdMessageType, chain: Chain, path: [UInt32], serialized: [UInt8],
                      extra: ((inout ProtoWriter) -> Void)? = nil, display: ColdOrderDisplay) -> ColdOrder {
        let opening = ColdWireMessage(type) { w in
            w.repeatedUInt32(1, path)
            w.bytes(2, serialized)
            extra?(&w)
        }
        return ColdOrder(kind: .signTransaction, family: family, chainID: chain.id, opening: ColdOrderMessage(opening), answers: [],
                         display: display, expectedResult: expected)
    }

    // Em todas: o que a espera do app mostra (valor e destino) e o que esta nos bytes que vao ao aparelho, lido dos campos
    // montados. Diferente: `displayMismatch`, e nada e entregue.

    /// NEAR: o Borsh da Transaction (`NEARTransferFields.serialized`).
    public static func build(_ tx: NEARTransfer, display: ColdOrderDisplay) throws -> ColdOrder {
        guard display.amount == tx.fields.deposit, display.destination == tx.fields.receiver.text else { throw ColdOrderError.displayMismatch }
        return order(.near, type: .nearSignTx, chain: .near, path: tx.path.components, serialized: try tx.fields.serialized(), display: display)
    }

    /// Aptos: o BCS da RawTransaction (`AptosRawTransaction.bcs`).
    public static func build(_ tx: AptosTransfer, display: ColdOrderDisplay) throws -> ColdOrder {
        guard display.amount == BigUInt(tx.raw.amount), display.destination == tx.raw.recipient.hex else { throw ColdOrderError.displayMismatch }
        return order(.aptos, type: .aptosSignTx, chain: .aptos, path: tx.path.components, serialized: tx.raw.bcs(), display: display)
    }

    /// Sui: o BCS da TransactionData (`SuiTransfer.transactionBytes`). Os bytes sao exatamente o `payFromGas` do valor e do
    /// destino da espera (as duas entradas Pure), com o mesmo remetente, gas e expiracao.
    public static func build(_ tx: SuiTransfer, display: ColdOrderDisplay) throws -> ColdOrder {
        let data = tx.data
        guard data.inputs.count == 2, case .pure(let amountBytes) = data.inputs[0], amountBytes.count == 8,
              case .pure(let recipientBytes) = data.inputs[1], let recipient = SuiAddress(bytes: recipientBytes)
        else { throw ColdOrderError.displayMismatch }
        let amount = amountBytes.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let rebuilt = SuiTransactionData.payFromGas(sender: data.sender, recipient: recipient, amount: amount, gas: data.gas, expiration: data.expiration)
        guard rebuilt == data, rebuilt.bcs() == tx.transactionBytes, display.amount == BigUInt(amount), display.destination == recipient.hex
        else { throw ColdOrderError.displayMismatch }
        return order(.sui, type: .suiSignTx, chain: .sui, path: tx.path.components, serialized: tx.transactionBytes, display: display)
    }

    /// TON: o BOC do corpo da carteira sem a assinatura e a versao dela (`wallet_version`, 0 = V4R2, 1 = V5R1).
    public static func build(_ tx: TONTransfer, display: ColdOrderDisplay) throws -> ColdOrder {
        guard tx.messages.count == 1, let message = tx.messages.first, try TONShown.matches(message, owner: tx.wallet.address, display: display)
        else { throw ColdOrderError.displayMismatch }
        let version: UInt64 = tx.wallet.version == .v5r1 ? 1 : 0
        return order(.ton, type: .tonSignTx, chain: .ton, path: tx.path.components, serialized: tx.unsignedBodyBOC,
                     extra: { $0.uint(3, version) }, display: display)
    }

    /// Polkadot Asset Hub: o payload SCALE de assinatura (`PolkadotTransferFields.payload`).
    public static func build(_ tx: PolkadotTransfer, display: ColdOrderDisplay) throws -> ColdOrder {
        guard display.amount == tx.fields.amount, display.destination == tx.fields.destination.ss58 else { throw ColdOrderError.displayMismatch }
        return order(.polkadot, type: .polkadotSignTx, chain: .polkadot, path: tx.path.components, serialized: tx.fields.payload, display: display)
    }

    /// A volta: uma mensagem do tipo de assinatura da rede, com os 64 bytes; o `assemble` confere a Ed25519 com a chave da conta
    /// sobre o digesto do app. Assinatura de outra chave ou de outra transacao: o alarme, e nada sai.
    static func signed(_ transaction: any SignableTransaction, family: ColdOrder.Family, result: [ColdOrderMessage]) throws -> SignedTransaction {
        let type: ColdMessageType
        switch family {
        case .near: type = .nearTxSignature
        case .aptos: type = .aptosTxSignature
        case .sui: type = .suiTxSignature
        case .ton: type = .tonTxSignature
        case .polkadot: type = .polkadotTxSignature
        default: throw ColdOrderError.unsupported(transaction.chain.id)
        }
        guard result.count == 1, let message = result.first else { throw ColdOrderError.malformedResult("\(result.count) mensagens") }
        guard message.type == type.rawValue else { throw ColdOrderError.unexpectedResult(ColdDevice.messageName(message.type)) }
        guard let signature = try ProtoReader(message.payload).bytes(1), signature.count == 64 else {
            throw ColdOrderError.malformedResult("assinatura \(transaction.chain.id)")
        }
        do {
            return try transaction.assemble(with: [ProducedSignature(bytes: signature)])
        } catch SigningError.expired {
            throw ColdOrderError.expired
        } catch {
            throw ColdOrderError.signatureMismatch
        }
    }

    /// O tipo da mensagem que leva o resultado de cada familia nova.
    static func resultType(_ family: ColdOrder.Family) -> UInt16? {
        switch family {
        case .near: return ColdMessageType.nearTxSignature.rawValue
        case .aptos: return ColdMessageType.aptosTxSignature.rawValue
        case .sui: return ColdMessageType.suiTxSignature.rawValue
        case .ton: return ColdMessageType.tonTxSignature.rawValue
        case .polkadot: return ColdMessageType.polkadotTxSignature.rawValue
        default: return nil
        }
    }
}

/// O que a mensagem TON leva, contra a espera: TON para o destino (o valor da mensagem), ou o USDT (o corpo `transfer` do
/// jetton, para a carteira jetton do proprio dono, com o valor e o destino do corpo).
enum TONShown {
    static func matches(_ message: TONOutgoingMessage, owner: TONAddress, display: ColdOrderDisplay) throws -> Bool {
        guard let body = message.body, message.destination == (try TONJetton.usdtWallet(owner: owner)) else {
            return message.amount == display.amount && message.destination.raw == display.destination
        }
        var slice = body.beginParse()
        guard try slice.loadUInt(bits: 32) == UInt64(TONJetton.transferOp) else { return false }
        _ = try slice.loadUInt(bits: 64)
        let amount = try slice.loadCoins()
        guard let destination = try slice.loadAddress() else { return false }
        return amount == display.amount && destination.raw == display.destination
    }
}
