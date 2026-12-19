import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

// O que os motores EVM (envio, historico e troca) tem em comum.
//
// - A conta que assina e remontada da chave publica derivada, e o endereco guardado tem
//   de bater com ela: um endereco "do dono" que viesse separado poderia ser de outra
//   conta.
// - O ativo sai da lista curada (`TokenRegistry`), com contrato e casas decimais
//   compilados. Um `Asset` que nao esteja la nao vira transacao.
// - Os bytes assinados so saem para a rede depois de conferidos contra a transacao do
//   plano, e em ordem de nonce.

/// Os motivos de recusa proprios dos motores EVM. A tela nunca ve este tipo: ele passa
/// por `EVMEngineMessages` e vira `SendEngineError.message`.
enum EVMEngineFailure: Error, Equatable, Sendable {
    /// O pedido e de outra rede que nao a deste motor.
    case wrongChain
    /// A conta derivada nao e desta rede, ou o endereco guardado nao e o da chave.
    case accountMismatch
    /// Token fora da lista curada, ou com casas decimais diferentes das compiladas.
    case assetNotListed
    /// Moeda custom cujas casas decimais na rede nao sao mais as salvas.
    case customDecimalsChanged
    /// Token fora da lista na troca: as casas na rede nao sao as que a carteira mostrou.
    case unlistedDecimalsChanged
    /// Tag, memo ou comentario num envio EVM, que nao tem esse campo.
    case tagNotSupported
    /// O plano saiu com um destinatario diferente do pedido.
    case recipientMismatch
    /// A simulacao do `transfer` devolveu `false`: o token recusaria sem reverter.
    case transferReturnedFalse
    /// Os bytes assinados nao sao as transacoes do plano, ou nao estao em sequencia.
    case batchMismatch
    /// Parte do lote foi transmitida e parte nao.
    case partialBroadcast
    /// Auditoria 5 de 17/12/2026, L-3: the `approve(spender, 0)` to a limit-order book of a token that needs the reset went out
    /// (in this attempt or an earlier one) and the `approve(spender, N)` after it did not: the allowance is zero, and the open orders of that
    /// token on that book do not fill until the next order sets it again.
    case allowanceResetOnly
    /// Final audit of the bridge branch of 19/12/2026, F1: the reset went out and the set after it failed without proof that
    /// it never lands (a gateway error, underpriced, insufficient funds, a silent operator, a dropped connection). The set may
    /// still land, or the allowance may be zero: the text says both, and sends the owner to the Activity.
    case allowanceResetUnconfirmed
    /// A cotacao nao e deste pedido (outro par, outro valor, provedor desconhecido).
    case quoteMismatch
    /// Com a Escalibur Cold: a rede nao e uma das que o aparelho tem (Unichain, Sonic, X Layer), ou a perna nao e de uma
    /// fonte que ele le nesta rede.
    case coldNetworkMissing
    /// Com a Escalibur Cold: toda rota cotada passa do tamanho de calldata que o aparelho le.
    case coldRouteTooLarge
    case quoteExpired
    /// O garantido da recotacao ficou abaixo do minimo que a tela mostrou.
    case priceMoved
    /// O impacto no preco subiu desde a cotacao e agora pede a confirmacao do dono; ou, na faixa vermelha (a partir de 15%),
    /// saiu do aceite (`TradeImpactGap.covers`: outra faixa, ou mais de 1 ponto pior que o aceito).
    case riskIncreased
    /// O impacto a partir de 15% (`TradeImpactGap`) chegou ao plano sem o aceite do dono (decisao do dono em 09/12/2026).
    case priceImpactNotAccepted
    /// A cotacao sem comparacao (`TradeQuote.unanchored`) chegou ao plano sem o aceite do dono.
    case unanchoredNotAccepted
    /// Na cotacao sem comparacao, a recotacao garante menos que o minimo que o dono aceitou.
    case belowAcceptedMinimum
    /// A cotacao mais de 5% abaixo do preco de mercado (`TradeQuote.belowMarketBps`) chegou ao plano sem o aceite do dono.
    case belowMarketNotAccepted
    /// O desvio contra o preco de mercado mudou de faixa ou piorou mais de 1 ponto desde o aceite (ou passou a pedir aviso).
    case belowMarketChanged
    /// Nenhum provedor devolveu cotacao valida.
    case noQuote
    /// Houve cotacoes, mas todas foram recusadas pela validacao.
    case allQuotesRefused
    /// O token comprado cobra mais que `TradeTransferFee.refuseBps` (30%) por transferencia: a carteira nao compra.
    case transferFeeTooHigh(bps: UInt32)
    /// Na sonda, o token nao pode ser mandado ao pool nem a outro endereco: nao se vende, e a carteira nao compra.
    case transferFeeSaleBlocked
    /// A taxa do token passa de 10% e o dono nao aceitou esta taxa (ou ela subiu desde o aceite).
    case transferFeeNotAccepted(bps: UInt32)
    /// Nenhum provedor que executa token com taxa tem rota agora.
    case transferFeeNoRoute(bps: UInt32)
    /// O valor passa do limite por transferencia que o contrato do token impoe agora (`TokenRegistry.transferLimitGetters`),
    /// lido em duas fontes: a transferencia reverteria na rede.
    case transferLimitExceeded(limit: BigUInt, decimals: Int, symbol: String)
    /// C1: a simulacao entregou menos que o esperado, numa rota de quem nao executa token com taxa: o token cobra uma taxa
    /// que a sonda nao mediu, agora guardada para a cotacao seguinte.
    case transferFeeFoundInSimulation(bps: UInt32)
    /// M1: a mesma perda, com os dois tokens passando pela sonda: nao e atribuida a nenhum nem guardada.
    case simulationShortfall(bps: UInt32)
    /// M1: a perda que veio da simulacao (`TradeTransferFee.fromSimulation`) sem o aceite do dono, que ela pede em qualquer valor.
    case simulatedLossNotAccepted(bps: UInt32)
    case limitOrdersUnavailable
    /// O preco-alvo nao cabe num decimal exato que reproduza o minimo pedido.
    case limitPriceNotRepresentable
    /// Ja existe ordem aberta vendendo o mesmo token.
    case openOrderExists
    /// O plano da ordem limite venceu ou nao foi montado por este app.
    case pendingOrderMissing
    /// A autorizacao (ou o embrulho) da ordem limite falhou na cadeia.
    case prerequisiteFailed
    /// A autorizacao da ordem limite nao confirmou a tempo.
    case prerequisiteTimedOut
    /// O cancelamento nao e de ordens desta conta.
    case invalidOrderReference
}

/// Um ativo do pedido, ja conferido contra a lista curada.
enum EVMResolvedAsset: Sendable, Equatable {
    case native
    case token(EVMToken)

    func tradeAsset(on chain: Chain) -> TradeAsset {
        switch self {
        case .native: return .native(chain)
        case .token(let token): return .token(token)
        }
    }
}

enum EVMEngineSupport {
    /// As redes EVM com motor: as sete compiladas, cada uma com chainId e perfil de taxa.
    static func isSupported(_ chain: Chain) -> Bool {
        chain.family == .evm && chain.evmChainID != nil && EVMFeeProfile.for(chain) != nil
    }

    /// A conta que assina, remontada da chave publica derivada. O endereco guardado tem
    /// de ser o que sai da chave, e a conta tem de ser desta rede.
    static func account(_ derived: DerivedAccount, chain: Chain) throws -> EVMAccount {
        guard derived.chainID == chain.id else { throw EVMEngineFailure.accountMismatch }
        let account: EVMAccount
        do {
            account = try EVMAccount(path: derived.path, publicKey: derived.publicKey)
        } catch {
            throw EVMEngineFailure.accountMismatch
        }
        guard Address.sameRecipient(derived.address, account.address.checksummed, chain: chain) else {
            throw EVMEngineFailure.accountMismatch
        }
        return account
    }

    /// O dono do historico: a conta remontada da chave, como no envio; na carteira de observacao, o endereco observado
    /// (so leitura: montar e assinar continuam exigindo `account`).
    static func historyOwner(_ derived: DerivedAccount, chain: Chain) throws -> EVMAddress {
        guard derived.isAddressOnly else { return try account(derived, chain: chain).address }
        guard derived.chainID == chain.id, let address = try? EVMAddress(derived.address) else { throw EVMEngineFailure.accountMismatch }
        return address
    }

    /// O ativo do pedido pela lista curada. Do `Asset` que o app manda so se usa o
    /// contrato para achar a entrada; simbolo e casas decimais vem da lista, e casas
    /// diferentes recusam (o valor digitado seria lido em outra escala).
    ///
    /// `allowCustom` (so o envio): uma moeda custom do dono, fora da lista, vira token com
    /// o contrato e as casas salvas. O motor rele as casas na rede, em dois provedores,
    /// antes de montar (`EVMSendEngine`), e a revisao leva o aviso de nao verificado.
    /// Contrato da lista nunca vira custom: com o mesmo contrato, vale a lista.
    /// `allowCustom`: a moeda que o dono adicionou (envio). `allowUnlisted`: tambem o
    /// token fora da lista que a carteira tem (troca e ordem limite); as casas dele sao
    /// conferidas na rede, em dois provedores, antes de qualquer plano.
    static func resolve(_ asset: Asset, on chain: Chain, allowCustom: Bool = false, allowUnlisted: Bool = false) throws -> EVMResolvedAsset {
        guard asset.chainID == chain.id else { throw EVMEngineFailure.assetNotListed }
        switch asset.kind {
        case .native:
            guard asset.decimals == chain.nativeDecimals else { throw EVMEngineFailure.assetNotListed }
            return .native
        case .token(let contract):
            if let listed = TokenRegistry.find(chainID: chain.id, contract: contract) {
                guard listed.decimals == asset.decimals, case .token(let listedContract) = listed.kind,
                      let address = try? EVMAddress(listedContract), let decimals = UInt8(exactly: listed.decimals)
                else { throw EVMEngineFailure.assetNotListed }
                return .token(EVMToken(chain: chain, contract: address, symbol: listed.symbol, decimals: decimals))
            }
            guard (allowCustom && asset.isCustom) || (allowUnlisted && asset.origin != nil), let address = try? EVMAddress(contract),
                  let decimals = UInt8(exactly: asset.decimals), decimals <= 36
            else { throw EVMEngineFailure.assetNotListed }
            let symbol = TokenSafety.clean(asset.symbol, limit: TokenSafety.symbolLimit)
            return .token(EVMToken(chain: chain, contract: address, symbol: symbol.isEmpty ? String(address.checksummed.prefix(6)) : symbol, decimals: decimals))
        case .issued:
            throw EVMEngineFailure.assetNotListed
        }
    }

    /// Destinos que um envio nunca aceita (docs/seguranca.md 4.8): routers e spenders da
    /// troca, os contratos da CoW, os tokens da lista e o nativo embrulhado. Valor mandado
    /// a eles nao chega a carteira de ninguem, e "enviar para o contrato do token" e o
    /// erro que prende o saldo para sempre.
    static func sendPolicy(_ chain: Chain) -> EVMCallPolicy {
        var blocked = Set<EVMAddress>()
        for router in TradeAllowlist.routers(on: chain) {
            blocked.insert(router.address)
            blocked.insert(router.spender)
        }
        if CoWProtocol.supports(chain) {
            blocked.insert(CoWProtocol.settlement)
            blocked.insert(CoWProtocol.vaultRelayer)
        }
        if let wrapped = CoWProtocol.wrappedNative(on: chain) { blocked.insert(wrapped.contract) }
        for asset in TokenRegistry.assets(on: chain) {
            if case .token(let contract) = asset.kind, let address = try? EVMAddress(contract) { blocked.insert(address) }
        }
        return EVMCallPolicy(blockedRecipients: blocked)
    }

    static func speed(_ level: FeeLevel) -> EVMFeeSpeed {
        switch level {
        case .slow: return .slow
        case .normal: return .normal
        case .fast: return .fast
        }
    }

    /// A mesma revisao com avisos a mais. O plano e remontado com as mesmas transacoes e
    /// o mesmo instante de criacao, para o prazo de 60 s continuar contando do mesmo ponto.
    static func adding(_ warnings: [PlanReview.Warning], to plan: SigningPlan) -> SigningPlan {
        plan.addingWarnings(warnings)
    }

    // MARK: Lote assinado

    /// Os bytes assinados sao a transacao do plano: mesma rede, tipo 2, os campos sem
    /// assinatura sao o comeco da lista assinada (chainId ate accessList; depois vem
    /// yParity, r e s) e o id e o keccak dos bytes. Pega lote trocado ou fora de ordem
    /// antes de qualquer transmissao. Os planos destes motores so montam tipo 2.
    static func matches(_ signed: SignedTransaction, _ transaction: EVMTransaction) -> Bool {
        guard signed.chainID == transaction.chain.id, transaction.transactionType == 2,
              signed.raw.first == 0x02, transaction.signingPayload.first == 0x02,
              signed.id.lowercased() == Hex.encode(Hash.keccak256(signed.raw), prefix: true),
              let unsigned = EVMRLPList.payload(transaction.signingPayload.dropFirst()),
              let assembled = EVMRLPList.payload(signed.raw.dropFirst())
        else { return false }
        // yParity (1 byte) mais r e s (ate 33 bytes cada, com prefixo).
        let signatureBytes = assembled.count - unsigned.count
        return (3...67).contains(signatureBytes) && assembled.starts(with: unsigned)
    }

    /// Emparelha o lote assinado com as transacoes do plano, na mesma ordem, e devolve os
    /// pares em ordem de nonce. Exige nonces em sequencia, sem buraco nem repeticao: uma
    /// transacao com nonce a frente ficaria parada ate alguem preencher o buraco.
    static func pairs(_ signed: [SignedTransaction], _ transactions: [EVMTransaction]) throws -> [(EVMTransaction, SignedTransaction)] {
        guard !transactions.isEmpty, signed.count == transactions.count else { throw EVMEngineFailure.batchMismatch }
        let paired = zip(transactions, signed).map { ($0, $1) }
        guard paired.allSatisfy({ matches($0.1, $0.0) }) else { throw EVMEngineFailure.batchMismatch }
        let ordered = paired.sorted { $0.0.nonce < $1.0.nonce }
        for (index, pair) in ordered.enumerated() where pair.0.nonce != ordered[0].0.nonce + UInt64(index) {
            throw EVMEngineFailure.batchMismatch
        }
        return ordered
    }

    /// Transmite um por um, em ordem de nonce, e devolve os ids calculados aqui a partir
    /// dos bytes. Se um falhar depois de outro ter saido, o erro diz que o lote ficou
    /// pela metade: a tela manda conferir a Atividade em vez de repetir.
    /// Os mesmos bytes ja entraram num bloco: o reenvio de uma transmissao incerta recebe "nonce baixo", e
    /// o recibo deles em duas fontes prova que sairam (terceira passada da auditoria de 03/11/2026; antes a
    /// tela dizia que outra transacao tinha entrado antes, e o cancelamento da edicao parava ali).
    static func alreadyMined(_ error: Error, id: String, chain: Chain, reader: EVMReader) async -> Bool {
        guard case ReaderError.broadcastRejected(.nonceTooLow, _) = error else { return false }
        switch try? await reader.status(of: id, chain: chain) {
        case .confirmed?, .failed?: return true
        default: return false
        }
    }

    /// `beforeEach`: so avisa, com a posicao em `ordered`, logo antes de cada transacao sair (o andamento da ordem limite).
    /// Nao muda a ordem, os nonces nem o que conta como erro.
    /// Auditoria 3 de 17/12/2026, L-B: `gate`, conferido logo antes de CADA transmissao (a sessao que assinou ainda e a de
    /// agora). Falso: nada mais sai, e `EVMBroadcastStopped` diz o que ja saiu e o que nunca saiu.
    ///
    /// Auditoria 5 de 17/12/2026, L-3: `approve(spender, 0)` followed by `approve(spender, N)` to a limit-order book (the tokens
    /// that need the reset, `EVMPlanner`; `completesReset`) is one step for the gates: once the reset went out, the set goes out
    /// without `gate` or `mayPost` (a lock between the two left the allowance at zero, and every open order of the token on that
    /// book stopped filling). `landed`:
    /// the transaction just before `ordered[0]` when it already went out in an earlier attempt (the resend skips what
    /// confirmed). If the set then fails to go out, `EVMEngineFailure.allowanceResetOnly` says the allowance is zero.
    ///
    /// Audit of 17/12/2026, A-I1: the reset at `ordered[0]` that `ledger` says an earlier attempt already handed to a
    /// broadcast may be out (or mined) already: it and its set skip the gates too, as with `landed`, so a lock between the two
    /// attempts never leaves the allowance at zero. A-I2: `allowanceResetOnly` only when the set was definitely refused
    /// (`provedNotSent`); a set whose fate is unknown (timeout, dropped connection, a refusal that does not prove) is
    /// `allowanceResetUnconfirmed` (F1), which says the allowance may be zero and sends the owner to the Activity.
    /// `partialBroadcast` stays for the partial batches that are not the reset.
    static func broadcast(
        _ ordered: [(EVMTransaction, SignedTransaction)], chain: Chain, route: EVMBroadcastRoute, reader: EVMReader,
        beforeEach: (Int) -> Void = { _ in }, gate: (@Sendable () async -> Bool)? = nil,
        mayPost: (@Sendable () async -> Bool)? = nil, ledger: EVMBroadcastLedger? = nil, landed: EVMTransaction? = nil
    ) async throws -> [String] {
        var ignored: Error?
        return try await broadcast(ordered, chain: chain, route: route, reader: reader, beforeEach: beforeEach, gate: gate,
                                   mayPost: mayPost, ledger: ledger, landed: landed, firstRefusal: &ignored)
    }

    /// The same broadcast. `firstRefusal`: the raw error of the first transaction when it fails (with every operator's reason,
    /// `BroadcastSplitRefusal`), for the caller that decides with `provedNotSent` that nothing went out (the bridge, re-audit of
    /// 19/12/2026, info iv). What is thrown is the same as above.
    static func broadcast(
        _ ordered: [(EVMTransaction, SignedTransaction)], chain: Chain, route: EVMBroadcastRoute, reader: EVMReader,
        beforeEach: (Int) -> Void = { _ in }, gate: (@Sendable () async -> Bool)? = nil,
        mayPost: (@Sendable () async -> Bool)? = nil, ledger: EVMBroadcastLedger? = nil, landed: EVMTransaction? = nil,
        firstRefusal: inout Error?
    ) async throws -> [String] {
        var ids = [String]()
        var resetHanded = false
        if ordered.count > 1, Self.completesReset(ordered[1].0, after: ordered[0].0), let ledger {
            resetHanded = await ledger.neverHanded([ordered[0].1.id]).isEmpty
        }
        for (index, (transaction, signed)) in ordered.enumerated() {
            let completesReset = Self.completesReset(transaction, after: index > 0 ? ordered[index - 1].0 : landed)
                || (index == 0 && resetHanded)
            if !completesReset, let gate, !(await gate()) {
                throw EVMBroadcastStopped(sent: ids, unsent: ordered[index...].map(\.1.id))
            }
            // Auditoria 4, INFO b: e o envio em lote ainda corre (conferido por ultimo, logo antes da transmissao).
            if !completesReset, let mayPost, !(await mayPost()) {
                throw EVMBroadcastStopped(sent: ids, unsent: ordered[index...].map(\.1.id), senderStopped: true)
            }
            beforeEach(index)
            let local = Hex.encode(Hash.keccak256(signed.raw), prefix: true)
            // L-1: daqui em diante a transacao pode ter saido, nesta tentativa ou numa seguinte.
            await ledger?.note(signed.id)
            do {
                let receipt = try await reader.broadcastTellingSilence(signed, chain: chain, route: route)
                guard receipt.id.lowercased() == local else { throw ReaderError.broadcastMismatch }
            } catch let thrown {
                // Audit of 17/12/2026, L3: a refusal with another operator silent comes as `BroadcastUnanswered`. Everything
                // but the allowance verdict reads the refusal itself, as before (`refusal`).
                let error = Self.refusal(thrown)
                if await alreadyMined(error, id: local, chain: chain, reader: reader) {
                    ids.append(local)
                    continue
                }
                // Re-audit of 19/12/2026 (pre-existing, low): "zeroed" only when the set provably never lands (`provedNotSent`).
                // Otherwise (a gateway-style error that may have relayed the bytes, underpriced or insufficient funds on every
                // answering node, silence) the set may land or the allowance may be zero: `allowanceResetUnconfirmed` says
                // both (final audit, F1; the generic `partialBroadcast` said nothing about the open orders).
                if completesReset, index > 0 || landed != nil {
                    throw Self.provedNotSent(thrown) ? EVMEngineFailure.allowanceResetOnly : EVMEngineFailure.allowanceResetUnconfirmed
                }
                // Audit of 17/12/2026, info c: on the first transaction a refusal with another operator silent stays
                // `BroadcastUnanswered`. As the refusal itself, every caller already took it as uncertain (the unsure screen,
                // the bytes kept for "Enviar de novo"), but the text said "Nada foi debitado"; the silent one may have passed
                // the bytes on. The text now says so (`EVMEngineMessages.specific`).
                if ids.isEmpty {
                    firstRefusal = thrown
                    throw thrown is BroadcastUnanswered ? thrown : error
                }
                throw EVMEngineFailure.partialBroadcast
            }
            ids.append(local)
        }
        return ids
    }

    /// The broadcast was refused in a way that proves these bytes never land (bridge audit of 19/12/2026, L3; re-audit, info iv
    /// and the allowance verdict). Only this drops what was signed (the bridge record, its nonce-queue entry) or says the
    /// allowance stayed at zero:
    /// - no operator even took the request (HTTP 429 or 403);
    /// - every operator that answered refused it, EACH for a reason that holds on any node: the nonce already used by another
    ///   transaction (`nonceTooLow`; the bytes themselves already mined are checked before, `alreadyMined`), an invalid
    ///   signature, or the wrong network (the chain id), which the bytes never stop having. Operators that disagree come as
    ///   `BroadcastSplitRefusal`, and every reason must prove.
    /// Not proof: a refusal with another operator silent (`BroadcastUnanswered`), a reason with no known meaning (`other`: an
    /// "internal error" or "upstream timeout" from a gateway answering HTTP 200 may have relayed the bytes), what depends on the
    /// node and the moment (`underpriced`, `insufficientFunds`, `nonceTooHigh`), a timeout, a dropped connection or a 5xx.
    static func provedNotSent(_ error: Error) -> Bool {
        if error is BroadcastUnanswered { return false }
        if let split = error as? BroadcastSplitRefusal { return !split.reasons.isEmpty && split.reasons.allSatisfy(proves) }
        if case ReaderError.broadcastRejected(let reason, _)? = error as? ReaderError { return proves(reason) }
        switch error as? HTTPClient.Failure {
        case .status(429), .status(403): return true
        default: return false
        }
    }

    /// The refusal reasons that hold on any node for the same bytes.
    static func proves(_ reason: BroadcastRejection) -> Bool { [.nonceTooLow, .invalidSignature, .wrongNetwork].contains(reason) }

    /// The refusal inside `BroadcastUnanswered` or `BroadcastSplitRefusal` as the EVM engines read it
    /// (`ReaderError.broadcastRejected`, with the first reason, as before); any other error as it is.
    static func refusal(_ error: Error) -> Error {
        if let split = error as? BroadcastSplitRefusal, let first = split.reasons.first {
            return ReaderError.broadcastRejected(first, code: split.code)
        }
        guard let unanswered = error as? BroadcastUnanswered else { return error }
        return ReaderError.broadcastRejected(unanswered.reason, code: unanswered.code)
    }

    /// L-3 (17/12/2026): `transaction` is the `approve(spender, N)`, N above zero, that completes `previous`, the
    /// `approve(spender, 0)` of the same token to the same spender, at the next nonce, both without value. Only for the
    /// limit-order books (the CoW VaultRelayer and the 1inch router), whose allowance the open orders use: a swap router
    /// left at zero stops nothing, and there the gates stay as they were.
    static func completesReset(_ transaction: EVMTransaction, after previous: EVMTransaction?) -> Bool {
        guard let previous, previous.to == transaction.to, previous.value.isZero, transaction.value.isZero,
              transaction.nonce == previous.nonce + 1, previous.data.count == 68, transaction.data.count == 68,
              let spender = EVMAddress(bytes: Array(transaction.data[16..<36])),
              spender == CoWProtocol.vaultRelayer || spender == OneInchProtocol.router else { return false }
        let amount = BigUInt(bigEndian: Array(transaction.data[36..<68]))
        return !amount.isZero && previous.data == ERC20.approve(spender: spender, amount: 0)
            && transaction.data == ERC20.approve(spender: spender, amount: amount)
    }
}

/// O cabecalho de lista RLP, so o necessario para comparar a transacao sem assinatura com
/// a assinada. Nada que vem de provedor passa por aqui: os dois lados sao bytes locais.
enum EVMRLPList {
    /// O conteudo de uma lista RLP que ocupa exatamente `bytes`, ou `nil`.
    static func payload(_ bytes: ArraySlice<UInt8>) -> ArraySlice<UInt8>? {
        guard let first = bytes.first else { return nil }
        let start = bytes.startIndex
        switch first {
        case 0xC0...0xF7:
            let length = Int(first - 0xC0)
            guard bytes.count == 1 + length else { return nil }
            return bytes[(start + 1)...]
        case 0xF8...0xFF:
            let lengthOfLength = Int(first - 0xF7)
            guard lengthOfLength <= 4, bytes.count > 1 + lengthOfLength else { return nil }
            var length = 0
            for byte in bytes[(start + 1)...(start + lengthOfLength)] { length = length << 8 | Int(byte) }
            guard length >= 56, bytes.count == 1 + lengthOfLength + length else { return nil }
            return bytes[(start + 1 + lengthOfLength)...]
        default:
            return nil
        }
    }
}

/// Texto exato de valor, no formato da revisao (`EVMText` de EscaliburChains, que e
/// interno ao modulo): sem arredondar, virgula decimal, ponto de milhar, espaco nao
/// separavel antes do simbolo.
enum EVMEngineText {
    static func amount(_ value: BigUInt, decimals: Int, symbol: String) -> String {
        let digits = Array(value.decimalString)
        let padded = [Character](repeating: "0", count: max(0, decimals + 1 - digits.count)) + digits
        let integer = Array(padded.prefix(padded.count - decimals))
        var fraction = Array(padded.suffix(decimals))
        while fraction.last == "0" { fraction.removeLast() }
        let grouped = NumberStyle.current.group(String(integer))
        let number = NumberStyle.current.decimal(grouped, String(fraction))
        return number + "\u{00A0}" + symbol
    }

    static func amount(_ value: BigUInt, _ asset: TradeAsset) -> String {
        amount(value, decimals: asset.decimals, symbol: asset.symbol)
    }

    /// `2500` bps -> "25%"; `1250` -> "12,5%".
    static func percent(bps: Int) -> String {
        let integer = bps / 100
        var fraction = String(format: "%02d", bps % 100)
        while fraction.hasSuffix("0") { fraction.removeLast() }
        return NumberStyle.current.decimal(String(integer), fraction) + "%"
    }
}

// MARK: Limite por transferencia do token (pedido do dono, 08/12/2026)

extension EVMEngineSupport {
    /// O limite por transferencia que o contrato do token impoe agora, pelo getter publico (`TokenRegistry.transferLimitGetters`),
    /// com dois provedores concordando. `nil` para o token sem getter conhecido, ou sem leitura: a simulacao da transferencia
    /// exata em duas fontes continua recusando, antes de assinar, o que reverteria.
    static func transferLimit(of token: EVMToken, reader: EVMReader) async -> BigUInt? {
        guard let getter = TokenRegistry.transferLimitGetter(chainID: token.chain.id, contract: token.contract.checksummed) else { return nil }
        return try? await reader.uint256View(chain: token.chain, contract: token.contract, signature: getter)
    }

    /// Recusa o valor acima do limite do token, antes de assinar.
    static func checkTransferLimit(_ token: EVMToken, amount: BigUInt, reader: EVMReader) async throws {
        guard let limit = await transferLimit(of: token, reader: reader), amount > limit else { return }
        throw EVMEngineFailure.transferLimitExceeded(limit: limit, decimals: Int(token.decimals), symbol: token.symbol)
    }
}

/// Auditoria 3 de 17/12/2026, L-B: a transmissao parou antes de uma transacao (a sessao que assinou mudou). `sent`: as que ja
/// sairam (ficam na rede); `unsent`: os ids assinados que nunca sairam.
struct EVMBroadcastStopped: Error, Sendable {
    let sent: [String]
    let unsent: [String]
    /// Auditoria 4, INFO b: quem parou foi o envio em lote (`RenewSendGate`), nao a sessao.
    var senderStopped = false
}

/// Auditoria 4 de 17/12/2026, L-1: as transacoes assinadas que este processo ja entregou a uma transmissao, em QUALQUER
/// tentativa (o reenvio poe de volta na lista as transmitidas e ainda sem recibo). `unbroadcast` so leva as que nunca vieram
/// para ca: o nonce de uma autorizacao viva nunca sai da fila. So os ids, na memoria.
actor EVMBroadcastLedger {
    private var handed = Set<String>()
    func note(_ id: String) { handed.insert(id.lowercased()) }
    func neverHanded(_ ids: [String]) -> [String] { ids.filter { !handed.contains($0.lowercased()) } }
}
