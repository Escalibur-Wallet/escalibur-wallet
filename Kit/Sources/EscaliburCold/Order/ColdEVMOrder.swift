import EscaliburChains
import EscaliburCore

/// O montador do pedido EVM (PEDIDO-COMPLETO 1.2 e PEDIDO-FORMATO 4.2): a porta do `ethereum.sign_tx` e do
/// `sign_tx_eip1559` do trezorlib sobre a transacao do plano (`EVMTransaction`). Sem definicoes de rede ou de token neste
/// lote: o aparelho conhece as redes da propria lista e mostra "Rede desconhecida" ou "Token fora da lista" no resto
/// (DESIGN 4.14.2).
public enum ColdEVMOrder {
    /// O primeiro pedaco dos dados, na abertura (o mesmo corte do trezorlib).
    static let initialChunk = 1024
    /// Acima disso o aparelho nao tem leitura clara dos dados e o alerta ambar recusa (PEDIDO 1.2): a assinatura generica.
    public static let maximumGenericData = 6144
    /// A troca pelas fontes que o aparelho le (agregadores, Uniswap, PancakeSwap, ShibaSwap) vai ate 8.192 bytes (firmware
    /// escalibur-uniswap, e2ee2da26).
    public static let maximumData = 8192

    public static func build(_ tx: EVMTransaction, display: ColdOrderDisplay, maximumData: Int = maximumGenericData) throws -> ColdOrder {
        try build(path: tx.account.path.components, nonce: BigUInt(tx.nonce), fee: tx.fee, gasLimit: BigUInt(tx.gasLimit),
                  to: "0x" + Hex.encode(tx.to.bytes), value: tx.value, data: tx.data, chainID: tx.chainID, chain: tx.chain.id, display: display,
                  maximumData: maximumData)
    }

    /// O pedido a partir dos campos, como o `montar_evm_1559` e o `montar_evm_legado` da referencia (tools/pedido_lib.py):
    /// a abertura com os primeiros 1024 bytes e uma resposta (`EthereumTxAck`) para cada pedaco de 1024 que o aparelho
    /// pede depois, pela chave de deslocamento e tamanho. O `to` vai em minusculas: o aparelho le o endereco e mostra com
    /// o checksum dele.
    static func build(path: [UInt32], nonce: BigUInt, fee: EVMTransaction.Fee, gasLimit: BigUInt, to: String, value: BigUInt,
                      data: [UInt8], chainID: UInt64, chain: String, display: ColdOrderDisplay,
                      maximumData: Int = maximumGenericData) throws -> ColdOrder {
        guard data.count <= maximumData else { throw ColdOrderError.tooLarge(bytes: data.count) }
        let chunk = Array(data.prefix(initialChunk))
        let opening: ColdWireMessage
        switch fee {
        case .eip1559(let tip, let maxFee):
            opening = ColdWireMessage(.ethereumSignTxEIP1559) { w in
                w.repeatedUInt32(1, path)
                w.bytes(2, bigEndian(nonce))
                w.bytes(3, bigEndian(maxFee))
                w.bytes(4, bigEndian(tip))
                w.bytes(5, bigEndian(gasLimit))
                w.string(6, to)
                w.bytes(7, bigEndian(value))
                w.bytes(8, chunk)
                w.uint(9, UInt64(data.count))
                w.uint(10, chainID)
            }
        case .legacy(let gasPrice):
            opening = ColdWireMessage(.ethereumSignTx) { w in
                w.repeatedUInt32(1, path)
                w.bytes(2, bigEndian(nonce))
                w.bytes(3, bigEndian(gasPrice))
                w.bytes(4, bigEndian(gasLimit))
                // O `to` (campo 11) vem depois do gas_limit na declaracao do proto, e o trezorlib escreve nessa ordem.
                w.string(11, to)
                w.bytes(6, bigEndian(value))
                w.bytes(7, chunk)
                w.uint(8, UInt64(data.count))
                w.uint(9, chainID)
            }
        }
        var answers: [ColdOrderAnswer] = []
        var offset = chunk.count
        while offset < data.count {
            let piece = Array(data[offset..<min(offset + initialChunk, data.count)])
            answers.append(ColdOrderAnswer(key: .evmData(offset: UInt32(offset), size: UInt16(piece.count)),
                                           message: ColdOrderMessage(ColdWireMessage(.ethereumTxAck) { $0.bytes(1, piece) })))
            offset += piece.count
        }
        // O resultado e um EthereumTxRequest com v, r e s (uns 70 bytes).
        return ColdOrder(
            kind: .signTransaction, family: .evm, chainID: chain, opening: ColdOrderMessage(opening), answers: answers,
            display: display, expectedResult: ColdOrderExpectedResult(signatures: 1, bytes: 66...80)
        )
    }

    /// Inteiro sem sinal em big-endian minimo (zero vira vazio), o `int_to_big_endian` do trezorlib.
    static func bigEndian(_ value: BigUInt) -> [UInt8] {
        var bytes = value.bigEndianBytes
        while bytes.first == 0 { bytes.removeFirst() }
        return bytes
    }
}

/// O montador do pedido Solana (PEDIDO-FORMATO 4.4): so a abertura `SolanaSignTx` com a mensagem inteira que o app montou
/// (os bytes que a assinatura cobre); a tabela fica vazia. O aparelho le a mensagem, mostra e assina; devolve
/// `SolanaTxSignature`.
public enum ColdSolanaOrder {
    /// A conta associada do destino num envio de token que nao a cria (`SolanaTxTokenAccountInfo`): com ela o aparelho mostra
    /// na placa a carteira que recebe (ele confere a derivacao), e nao so a conta de token.
    struct TokenAccountInfo: Equatable {
        let base: SolanaPublicKey
        let program: SolanaTokenProgram
        let mint: SolanaPublicKey
        let account: SolanaPublicKey
    }

    public static func build(_ tx: SolanaTransaction, display: ColdOrderDisplay) throws -> ColdOrder {
        try build(path: tx.signerPath.components, message: tx.messageBytes, display: display,
                  tokenAccount: tokenAccountInfo(tx.message, recipient: display.destination))
    }

    /// A conta de token do destino, quando o envio e um `TransferChecked` sem `Create`/`CreateIdempotent` antes (com a
    /// criacao, o aparelho deriva sozinho) e a conta e a associada da carteira digitada. Fora disso, nada.
    static func tokenAccountInfo(_ message: SolanaMessage, recipient: String) -> TokenAccountInfo? {
        guard message.version == .legacy, let wallet = try? SolanaPublicKey(base58: recipient) else { return nil }
        let keys = message.staticAccountKeys
        func key(_ index: UInt8) -> SolanaPublicKey? { Int(index) < keys.count ? keys[Int(index)] : nil }
        var found: TokenAccountInfo?
        for ix in message.instructions {
            guard let program = key(ix.programIDIndex) else { return nil }
            if program == SolanaProgramID.associatedToken { return nil }
            let tokenProgram: SolanaTokenProgram? = program == SolanaProgramID.token ? .token : program == SolanaProgramID.token2022 ? .token2022 : nil
            guard let tokenProgram, ix.data.first == 12, ix.accountIndexes.count >= 4,
                  let mint = key(ix.accountIndexes[1]), let destination = key(ix.accountIndexes[2]) else { continue }
            guard found == nil,
                  // A derivacao, como o aparelho confere (sem exigir a carteira na curva: o planejador ja recusa a que nao esta).
                  let ata = try? SolanaAssociatedToken.address(owner: wallet, mint: mint, tokenProgram: tokenProgram, allowOwnerOffCurve: true),
                  ata == destination
            else { return nil }
            found = TokenAccountInfo(base: wallet, program: tokenProgram, mint: mint, account: destination)
        }
        return found
    }

    static func build(path: [UInt32], message: [UInt8], display: ColdOrderDisplay, tokenAccount: TokenAccountInfo? = nil) throws -> ColdOrder {
        guard message.count <= SolanaTransaction.maxSerializedSize else { throw ColdOrderError.tooLarge(bytes: message.count) }
        let opening = ColdWireMessage(.solanaSignTx) { w in
            w.repeatedUInt32(1, path)
            w.bytes(2, message)
            // additional_info.token_accounts_infos: base_address, token_program, token_mint, token_account (base58).
            if let tokenAccount {
                var entry = ProtoWriter()
                entry.string(1, tokenAccount.base.base58)
                entry.string(2, tokenAccount.program.programID.base58)
                entry.string(3, tokenAccount.mint.base58)
                entry.string(4, tokenAccount.account.base58)
                var additional = ProtoWriter()
                additional.bytes(1, entry.bytes)
                w.bytes(3, additional.bytes)
            }
            // chunkify falso: o padrao que o trezorlib escreve.
            w.bool(5, false)
        }
        // O resultado e um SolanaTxSignature com a assinatura de 64 bytes.
        return ColdOrder(kind: .signTransaction, family: .solana, chainID: Chain.solana.id, opening: ColdOrderMessage(opening), answers: [],
                         display: display, expectedResult: ColdOrderExpectedResult(signatures: 1, bytes: 66...70))
    }
}

extension ColdOrderBuilder {
    /// O que o aparelho mostra num envio de Tron, XRP ou Stellar: o valor e o destino que o planejador gravou na transacao
    /// (`outgoing`, `recipient`). Sem os dois, nao e um envio que o app manda pela fria.
    static func sendDisplay(_ review: PlanReview, fee: BigUInt?, chain: Chain) throws -> ColdOrderDisplay {
        guard review.kind == .send, let outgoing = review.outgoing, let recipient = review.recipient else {
            throw ColdOrderError.unsupported(chain.id)
        }
        return ColdOrderDisplay(amount: outgoing.amount, assetID: outgoing.assetID, destination: recipient, fee: fee)
    }

    /// O que o aparelho mostra numa troca, numa ordem limite, num cancelamento ou numa linha de confianca do XRP Ledger e da
    /// Stellar: nada
    /// sai para outra conta, entao o destino e a propria conta, e a taxa e a da transacao. So a ordem (a ultima transacao do
    /// plano) leva o que se vende; a linha de confianca antes dela e o cancelamento nao movem valor. A troca imediata e igual:
    /// o que sai e o que a troca entrega, e quem recebe e a propria conta (XRP: a OfferCreate tudo ou nada; Stellar: o path
    /// payment para a propria conta).
    static func orderDisplay(_ review: PlanReview, last: Bool, owner: String, fee: BigUInt, chain: Chain) throws -> ColdOrderDisplay {
        switch review.kind {
        case .limitOrder, .swap:
            guard last else { return ColdOrderDisplay(amount: 0, assetID: chain.id, destination: owner, fee: fee) }
            guard let outgoing = review.outgoing, review.beneficiary == nil || review.beneficiary == owner else {
                throw ColdOrderError.unsupported(chain.id)
            }
            return ColdOrderDisplay(amount: outgoing.amount, assetID: outgoing.assetID, destination: owner, fee: fee)
        case .cancelOrder, .trustline:
            return ColdOrderDisplay(amount: 0, assetID: chain.id, destination: owner, fee: fee)
        default:
            throw ColdOrderError.unsupported(chain.id)
        }
    }
}

/// O montador de cada transacao de um plano ja validado, na ordem do plano. Uma ordem por transacao: a troca com
/// permissao vira dois pedidos em sequencia (galeria F).
public enum ColdOrderBuilder {
    /// As redes em que o app ja monta o pedido. O resto mostra "A Escalibur Cold ainda nao assina nesta rede".
    public static func supports(_ chain: Chain) -> Bool {
        ColdDevice.utxoCoin(chain) != nil
            || [.evm, .solana, .tron, .xrpl, .stellar, .cardano, .near, .aptos, .sui, .ton, .polkadot].contains(chain.family)
    }

    /// As redes que o envio do app ja oferece com a fria: Bitcoin, Litecoin e Dogecoin (familia 01), EVM, Tron, XRP,
    /// Stellar, Cardano e, desde 27/11/2026, NEAR, Aptos, Sui, TON e Polkadot (familias 09 a 0D). Tron, XRP, Stellar, Aptos,
    /// TON e Polkadot levam o prazo na propria transacao, e o planejador o estica para a fria (`SendRequest.signingWindow`);
    /// a Cardano vale 900 slots, a NEAR 86.400 blocos e a Sui a epoca seguinte. A Solana, desde 27/11/2026, com o nonce
    /// duravel da Escalibur (`SolanaDurableNonce`): o envio comeca avancando a conta de nonce desta carteira e nao vence; o
    /// primeiro envio da conta pede antes o "Preparar a Solana".
    public static func sendableFromApp(_ chain: Chain) -> Bool {
        ColdDevice.utxoCoin(chain) != nil
            || [.evm, .solana, .tron, .xrpl, .stellar, .cardano, .near, .aptos, .sui, .ton, .polkadot].contains(chain.family)
    }

    /// As redes EVM que o aparelho conhece pelo nome e pela moeda (`apps/ethereum/networks.py` e `cow_order.CHAINS` do
    /// firmware), em `ColdDeviceNetworks`. Nas outras redes
    /// EVM do app (Unichain, Sonic, X Layer) o aparelho nao tem a rede, e a troca, que ele so mostra com a rede e os tokens
    /// dela, nao sai pela fria.
    /// A lista e uma so, em `ColdDeviceNetworks` (EscaliburChains).
    public static var deviceEVMChainIDs: Set<UInt64> { ColdDeviceNetworks.evmChainIDs }

    /// O aparelho tem a rede: as EVM da lista acima; as outras familias, pela propria familia.
    public static func deviceKnows(_ chain: Chain) -> Bool { ColdDeviceNetworks.knows(chain) }

    /// `wallet`: a carteira do aparelho de que as contas foram lidas (`ColdAccounts.passphrase`). Vai no byte 7 de cada
    /// pacote; o aparelho confere com a que esta ligada nele e recusa a outra (`ComPassphrase`).
    public static func build(_ plan: SigningPlan, wallet: ColdOrder.Wallet = .standard) throws -> [ColdOrder] {
        try orders(plan).map { order in
            var order = order
            order.wallet = wallet
            return order
        }
    }

    /// As redes cuja familia o firmware ainda esta criando: o pedido nao monta (`formatPending`), sem tocar o aparelho.
    /// NEAR, Aptos, Sui, TON e Polkadot sairam daqui em 27/11/2026 (familias 09 a 0D).
    public static let awaitingFormat: Set<String> = []

    static func orders(_ plan: SigningPlan) throws -> [ColdOrder] {
        if awaitingFormat.contains(plan.chain.id) { throw ColdOrderError.formatPending }
        guard supports(plan.chain) else { throw ColdOrderError.unsupported(plan.chain.id) }
        let review = plan.review
        return try plan.transactions.enumerated().map { index, transaction in
            switch transaction {
            case let utxo as UTXOSignableTransaction:
                return try ColdBitcoinOrder.build(utxo)
            case let evm as EVMTransaction:
                // So a ultima transacao de um plano leva o que sai para o destino; as de antes (permissao) mostram a
                // propria transacao: valor nativo e o contrato.
                let last = index == plan.transactions.count - 1
                let display: ColdOrderDisplay
                if last, let outgoing = review.outgoing, let recipient = review.recipient ?? review.beneficiary {
                    display = ColdOrderDisplay(amount: outgoing.amount, assetID: outgoing.assetID, destination: recipient, fee: evm.maxExecutionCost)
                } else {
                    display = ColdOrderDisplay(amount: evm.value, assetID: plan.chain.id, destination: evm.to.checksummed, fee: evm.maxExecutionCost)
                }
                // A troca (a transacao para o router ou o agregador) vai ate 8.192 bytes; o resto, a assinatura generica.
                return try ColdEVMOrder.build(evm, display: display,
                                              maximumData: review.kind == .swap ? ColdEVMOrder.maximumData : ColdEVMOrder.maximumGenericData)
            case let solana as SolanaTransaction:
                let display: ColdOrderDisplay
                if let outgoing = review.outgoing, let recipient = review.recipient {
                    display = ColdOrderDisplay(amount: outgoing.amount, assetID: outgoing.assetID, destination: recipient, fee: 0)
                } else {
                    display = ColdOrderDisplay(amount: 0, assetID: plan.chain.id, destination: "", fee: 0)
                }
                return try ColdSolanaOrder.build(solana, display: display)
            case let tron as TronTransaction:
                // O TRX nao leva taxa no pedido (a rede queima banda) e o aparelho nao mostra; o token leva o `fee_limit`.
                let fee: BigUInt?
                if case .triggerSmartContract = tron.raw.contract { fee = tron.raw.feeLimit } else { fee = nil }
                return try ColdTronOrder.build(tron, display: try sendDisplay(review, fee: fee, chain: plan.chain))
            case let xrp as XRPLTransaction:
                let last = index == plan.transactions.count - 1
                let display = review.kind == .send ? try sendDisplay(review, fee: xrp.fee, chain: plan.chain)
                    : try orderDisplay(review, last: last, owner: xrp.signer.address, fee: xrp.fee, chain: plan.chain)
                return try ColdXRPOrder.build(xrp, display: display)
            case let stellar as StellarTransaction:
                let fee = BigUInt(UInt64(stellar.tx.fee))
                let display = review.kind == .send ? try sendDisplay(review, fee: fee, chain: plan.chain)
                    : try orderDisplay(review, last: true, owner: stellar.signer.address, fee: fee, chain: plan.chain)
                return try ColdStellarOrder.build(stellar, display: display)
            case let message as EIP712ValidatedMessage:
                // A ordem (ou o cancelamento) da CoW: nada sai para outro endereco, nem ha taxa de rede; a espera mostra o que
                // se vende e a conta que recebe.
                let display = ColdOrderDisplay(amount: review.outgoing?.amount ?? 0, assetID: review.outgoing?.assetID ?? plan.chain.id,
                                               destination: message.account.address.checksummed, fee: nil)
                return try ColdEIP712Order.build(message, display: display)
            case let near as NEARTransfer:
                return try ColdNewNetworkOrder.build(near, display: try sendDisplay(review, fee: nil, chain: plan.chain))
            case let aptos as AptosTransfer:
                let fee = BigUInt(aptos.raw.maxGasAmount) * BigUInt(aptos.raw.gasUnitPrice)
                return try ColdNewNetworkOrder.build(aptos, display: try sendDisplay(review, fee: fee, chain: plan.chain))
            case let sui as SuiTransfer:
                // O aparelho mostra o gas budget (o teto da taxa): a espera mostra o mesmo.
                return try ColdNewNetworkOrder.build(sui, display: try sendDisplay(review, fee: BigUInt(sui.data.gas.budget), chain: plan.chain))
            case let ton as TONTransfer:
                return try ColdNewNetworkOrder.build(ton, display: try sendDisplay(review, fee: nil, chain: plan.chain))
            case let polkadot as PolkadotTransfer:
                return try ColdNewNetworkOrder.build(polkadot, display: try sendDisplay(review, fee: nil, chain: plan.chain))
            case let cardano as CardanoTransfer:
                return try ColdCardanoOrder.build(cardano, display: try sendDisplay(review, fee: BigUInt(cardano.body.fee), chain: plan.chain))
            default:
                throw ColdOrderError.unsupported(plan.chain.id)
            }
        }
    }
}
