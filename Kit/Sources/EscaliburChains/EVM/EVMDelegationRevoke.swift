import EscaliburCore
import Foundation

// Remover o contrato instalado na conta por delegacao EIP-7702.
//
// E a UNICA transacao tipo 4 que a carteira monta, e a UNICA autorizacao EIP-7702 que ela assina. O `EVMCallGuard`
// continua recusando tipo 4 em todos os outros caminhos (`eip7702Authorization`); este arquivo nao passa por ele e nao
// aceita parametro de fora para o que e perigoso: nao existe como pedir outro endereco de delegado, outro chain_id,
// mais de uma tupla, dados, valor ou outro destino.
//
// A especificacao (eips.ethereum.org/EIPS/eip-7702, lida em 08/12/2026, status Final):
//
//   transacao:    0x04 || rlp([chain_id, nonce, max_priority_fee_per_gas, max_fee_per_gas, gas_limit, destination,
//                 value, data, access_list, authorization_list, signature_y_parity, signature_r, signature_s])
//   autorizacao:  [chain_id, address, nonce, y_parity, r, s]
//   o que a autorizacao assina:  keccak256(0x05 || rlp([chain_id, address, nonce]))
//   o que a transacao assina:    keccak256(0x04 || rlp(os dez primeiros campos))
//
// A forma exata que sai daqui:
//
//   0x04 || rlp([chainId da rede, nonce N, gorjeta, taxa maxima, gas, A PROPRIA CONTA, 0, vazio, [],
//                [[chainId da rede, 0x0000000000000000000000000000000000000000, N + 1, y, r, s]], y, r, s])
//
// - `address` zero: "If `address` is `0x0000000000000000000000000000000000000000`, do not write the delegation
//   indicator. Clear the account's code by resetting the account's code hash to the empty code hash".
// - nonce da autorizacao = N + 1: "The authorization list is processed before the execution portion of the
//   transaction begins, but after the sender's nonce is incremented", e o passo 6 exige "the nonce of `authority` is
//   equal to `nonce`". Quem envia e a propria conta, entao o nonce dela ja e N + 1 quando a tupla e conferida. Com N,
//   a tupla seria pulada calada e a transacao confirmaria sem remover nada.
// - `chain_id` da autorizacao: o da rede, nunca 0. O passo 1 aceita 0 ("Verify the chain ID is 0 or the ID of the
//   current chain"), e a assinatura com 0 valeria em todas as redes.
// - `s` baixo: passo 3, "Verify `s` is less than or equal to `secp256k1n/2`".
// - gas: o intrinseco e 21000 + `PER_EMPTY_ACCOUNT_COST` (25000) por tupla, sem dados nem access list: 46000. A conta
//   que assina a tupla existe, e `PER_EMPTY_ACCOUNT_COST - PER_AUTH_BASE_COST` (12500) volta como reembolso (o
//   reembolso total tem o teto de um quinto do gas usado, EIP-3529).
//
// Destino = a propria conta, e por que o codigo do delegado NAO roda nesta transacao: a lista de autorizacoes e
// processada ANTES da execucao (a frase acima), e a tupla desta transacao e valida SEMPRE que a transacao e valida. Sao
// equivalentes por construcao (revisao independente de 08/12/2026, B6): a mesma chave assina a tupla e a transacao, o
// chain_id da tupla e o da transacao, e o nonce da tupla e o da transacao mais um, que e o nonce da conta quando a tupla e
// conferida. O conferidor exige as tres coisas nos bytes (`EVMDelegationRevokeCheck.shape`). Uma transacao que a rede
// aceita (assinatura, chain_id e nonce dela certos) tem entao a tupla valida, o codigo da conta ja esta vazio quando a
// chamada comeca, e uma chamada sem dados a uma conta sem codigo nao executa nada. A fila de nonces vazia e as duas
// fontes de nonce de acordo sao para a transacao ser aceita com o nonce N, nao para a tupla. E a remocao nao volta atras
// mesmo se a execucao falhar: "if transaction execution results in failure [...], the processed delegation indicators is
// *not rolled back*".

public enum EVMDelegationRevokeError: Error, Equatable, Sendable {
    case notEVMChain
    /// A rede nao aceita transacao tipo 4 (medido em 08/12/2026: Avalanche).
    case networkWithoutSetCode
    /// A funcao de autorizacao so assina a remocao: o endereco zero.
    case authorizationNotZeroAddress
    /// chain_id 0 valeria em todas as redes.
    case authorizationChainIDZero
    case nonceOutOfRange
    case gasLimitOutOfRange
    /// A conta nao tem delegacao: nao ha o que remover.
    case accountNotDelegated
    /// Ha transacao desta conta em transito: o nonce da autorizacao so e certo com a fila vazia.
    case nonceQueueBusy
    /// As fontes de nonce nao concordam.
    case nonceSourcesDisagree
}

/// A assinatura de uma autorizacao ou da transacao: paridade, r e s.
struct EVMSetCodeSignature: Sendable, Equatable {
    var yParity: UInt8
    var r: BigUInt
    var s: BigUInt
}

/// Os campos de uma transacao tipo 4, com tudo como parametro. Interno ao modulo de proposito, como o
/// `EVMTransactionFields`: so os vetores de teste (transacoes reais de outras contas, com delegado e chain_id
/// quaisquer) e o `EVMDelegationRevoke` (que so preenche a remocao) o usam.
struct EVMSetCodeFields: Sendable, Equatable {
    struct Authorization: Sendable, Equatable {
        var chainID: BigUInt
        var address: [UInt8]
        var nonce: BigUInt
        var signature: EVMSetCodeSignature
    }

    static let transactionType: UInt8 = 0x04
    static let magic: UInt8 = 0x05
    /// `PER_EMPTY_ACCOUNT_COST`.
    static let perEmptyAccountCost: UInt64 = 25_000
    /// `PER_AUTH_BASE_COST`.
    static let perAuthBaseCost: UInt64 = 12_500

    var chainID: BigUInt
    var nonce: BigUInt
    var maxPriorityFeePerGas: BigUInt
    var maxFeePerGas: BigUInt
    var gasLimit: BigUInt
    var to: [UInt8]
    var value: BigUInt
    var data: [UInt8]
    var accessList: [RLP]
    var authorizations: [Authorization]

    /// `0x05 || rlp([chain_id, address, nonce])`: o keccak disto e o que a autorizacao assina.
    static func authorizationPayload(chainID: BigUInt, address: [UInt8], nonce: BigUInt) -> [UInt8] {
        [magic] + RLP.list([.uint(chainID), .bytes(address), .uint(nonce)]).encoded
    }

    private var body: [RLP] {
        let list = authorizations.map { item in
            RLP.list([
                .uint(item.chainID), .bytes(item.address), .uint(item.nonce),
                .uint(BigUInt(UInt64(item.signature.yParity))), .uint(item.signature.r), .uint(item.signature.s),
            ])
        }
        return [
            .uint(chainID), .uint(nonce), .uint(maxPriorityFeePerGas), .uint(maxFeePerGas), .uint(gasLimit), .bytes(to),
            .uint(value), .bytes(data), .list(accessList), .list(list),
        ]
    }

    /// `0x04 || rlp(os dez campos)`: o keccak disto e o que a transacao assina.
    var signingPayload: [UInt8] { [Self.transactionType] + RLP.list(body).encoded }

    func signed(_ signature: EVMSetCodeSignature) -> [UInt8] {
        [Self.transactionType] + RLP.list(body + [.uint(BigUInt(UInt64(signature.yParity))), .uint(signature.r), .uint(signature.s)]).encoded
    }
}

/// A mensagem de autorizacao EIP-7702 que a carteira assina. So existe a remocao.
public enum EVMRevokeAuthorization {
    /// As redes do app que aceitam transacao tipo 4, pelo chainId compilado. Medido em 08/12/2026, e so entra a rede com
    /// as duas provas: o `eth_estimateGas` de dois operadores do app cobra os 25000 da autorizacao (46000 e pouco, contra
    /// 21000 sem ela), e ha transacao tipo 4 real num bloco recente, com o hash conferido. Ethereum, Arbitrum, Base,
    /// Optimism, Polygon, BNB, Linea, Celo, Plasma e X Layer.
    /// De fora: a Avalanche (43114), onde os tres operadores ignoram a autorizacao e nao ha tipo 4 nos blocos; a Unichain
    /// (130) e a Sonic (146), onde a estimativa cobra a autorizacao mas nenhuma transacao tipo 4 apareceu em 700 blocos.
    static let supportedChainIDs: Set<UInt64> = [1, 42161, 8453, 10, 137, 56, 59144, 42220, 9745, 196]

    public static func supports(_ chain: Chain) -> Bool {
        guard chain.family == .evm, let id = chain.evmChainID else { return false }
        return supportedChainIDs.contains(id)
    }

    /// Os bytes cujo keccak a autorizacao assina. Recusa qualquer endereco que nao seja o zero, chain_id 0 e rede sem
    /// tipo 4: nao ha outro caminho no app para uma mensagem com o prefixo 0x05.
    public static func signingPayload(chain: Chain, address: EVMAddress, nonce: UInt64) throws -> [UInt8] {
        guard chain.family == .evm, let id = chain.evmChainID else { throw EVMDelegationRevokeError.notEVMChain }
        guard supports(chain) else { throw EVMDelegationRevokeError.networkWithoutSetCode }
        return try signingPayload(chainID: id, address: address.bytes, nonce: nonce)
    }

    /// A mesma recusa, com o chain_id como numero: so o teste (que tenta o 0) e a funcao de cima chamam.
    static func signingPayload(chainID: UInt64, address: [UInt8], nonce: UInt64) throws -> [UInt8] {
        guard address.count == 20, address.allSatisfy({ $0 == 0 }) else { throw EVMDelegationRevokeError.authorizationNotZeroAddress }
        guard chainID != 0 else { throw EVMDelegationRevokeError.authorizationChainIDZero }
        // "Verify the `nonce` is less than `2**64 - 1`."
        guard nonce < UInt64.max else { throw EVMDelegationRevokeError.nonceOutOfRange }
        return EVMSetCodeFields.authorizationPayload(chainID: BigUInt(chainID), address: address, nonce: BigUInt(nonce))
    }
}

/// A remocao montada: so o que varia entre uma remocao e outra. Destino, valor, dados, access list e a tupla nao sao
/// campos: saem da conta, da rede e do nonce.
public struct EVMDelegationRevoke: Sendable, Equatable {
    /// 21000 + 25000 da unica tupla: abaixo disso a rede recusa a transacao.
    public static let intrinsicGas: UInt64 = 21_000 + EVMSetCodeFields.perEmptyAccountCost
    /// Teto do limite de gas desta operacao. A execucao nao gasta nada alem do intrinseco; a folga e para as redes
    /// que cobram os dados da L1 em unidades de gas (Arbitrum).
    public static let maxGasLimit: UInt64 = 1_000_000

    public let chain: Chain
    public let account: EVMAccount
    /// O nonce da transacao. O da autorizacao e este mais um.
    public let nonce: UInt64
    public let maxPriorityFeePerGas: BigUInt
    public let maxFeePerGas: BigUInt
    public let gasLimit: UInt64

    init(chain: Chain, account: EVMAccount, nonce: UInt64, maxPriorityFeePerGas: BigUInt, maxFeePerGas: BigUInt, gasLimit: UInt64) throws {
        guard chain.family == .evm, chain.evmChainID != nil else { throw EVMDelegationRevokeError.notEVMChain }
        guard EVMRevokeAuthorization.supports(chain) else { throw EVMDelegationRevokeError.networkWithoutSetCode }
        guard nonce < UInt64.max - 1 else { throw EVMDelegationRevokeError.nonceOutOfRange }
        guard gasLimit >= Self.intrinsicGas, gasLimit <= Self.maxGasLimit else { throw EVMDelegationRevokeError.gasLimitOutOfRange }
        self.chain = chain
        self.account = account
        self.nonce = nonce
        self.maxPriorityFeePerGas = maxPriorityFeePerGas
        self.maxFeePerGas = maxFeePerGas
        self.gasLimit = gasLimit
    }

    public var chainID: UInt64 { chain.evmChainID ?? 0 }

    /// O nonce da conta quando a tupla e conferida: a transacao ja o incrementou.
    public var authorizationNonce: UInt64 { nonce + 1 }

    /// O maximo que a execucao pode custar, sem a taxa L1 das redes OP.
    public var maxExecutionCost: BigUInt { BigUInt(gasLimit) * maxFeePerGas }

    /// `0x05 || rlp([chainId, zero, nonce + 1])`, pela funcao que so aceita o endereco zero.
    public func authorizationPayload() throws -> [UInt8] {
        try EVMRevokeAuthorization.signingPayload(chain: chain, address: .zero, nonce: authorizationNonce)
    }

    func fields(_ authorization: EVMSetCodeSignature) -> EVMSetCodeFields {
        EVMSetCodeFields(
            chainID: BigUInt(chainID), nonce: BigUInt(nonce), maxPriorityFeePerGas: maxPriorityFeePerGas, maxFeePerGas: maxFeePerGas,
            gasLimit: BigUInt(gasLimit), to: account.address.bytes, value: 0, data: [], accessList: [],
            authorizations: [.init(chainID: BigUInt(chainID), address: EVMAddress.zero.bytes, nonce: BigUInt(authorizationNonce), signature: authorization)]
        )
    }
}

/// Onde a assinatura da autorizacao espera a transacao. A transacao assina por cima da tupla ja assinada, entao o
/// segundo pedido de assinatura so existe depois do primeiro: o assinador percorre as etapas do plano na ordem
/// (`Signer.sign`), monta a primeira (que guarda aqui a assinatura conferida) e so entao pergunta a segunda o que ela
/// assina. Sem a primeira, a segunda nao tem pedido nenhum, e a montagem falha: nada sai pela metade.
final class EVMRevokeSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var signature: EVMSetCodeSignature?

    func store(_ value: EVMSetCodeSignature) {
        lock.lock()
        signature = value
        lock.unlock()
    }

    func load() -> EVMSetCodeSignature? {
        lock.lock()
        defer { lock.unlock() }
        return signature
    }
}

/// Etapa 1 do plano: a autorizacao para o endereco zero. O que ela devolve nao se transmite: e a tupla assinada, que
/// so serve dentro da transacao da etapa 2.
public struct EVMRevokeAuthorizationStep: SignableTransaction {
    public let revoke: EVMDelegationRevoke
    let slot: EVMRevokeSlot

    public var chain: Chain { revoke.chain }

    /// Os bytes que vao ao keccak, conferidos pelo decodificador: vazio se nao forem exatamente a remocao.
    public var signingPayload: [UInt8] {
        guard let payload = try? revoke.authorizationPayload(),
              (try? EVMDelegationRevokeCheck.authorization(payload, chain: revoke.chain, transactionNonce: revoke.nonce)) != nil
        else { return [] }
        return payload
    }

    public var signingRequests: [SigningRequest] {
        let payload = signingPayload
        guard !payload.isEmpty else { return [] }
        return [SigningRequest(
            path: revoke.account.path, curve: .secp256k1, scheme: .ecdsaRecoverable,
            payload: Hash.keccak256(payload), expectedPublicKey: revoke.account.publicKey
        )]
    }

    public func assemble(with signatures: [ProducedSignature]) throws -> SignedTransaction {
        let payload = signingPayload
        guard signatures.count == 1, !payload.isEmpty else { throw SigningError.wrongSignatureCount }
        let (r, s, recoveryID) = try EVMSignature.check(signatures[0], digest: Hash.keccak256(payload), publicKey: revoke.account.publicKey)
        let signature = EVMSetCodeSignature(yParity: recoveryID, r: BigUInt(bigEndian: r), s: BigUInt(bigEndian: s))
        slot.store(signature)
        let raw = RLP.list([
            .uint(BigUInt(revoke.chainID)), .bytes(EVMAddress.zero.bytes), .uint(BigUInt(revoke.authorizationNonce)),
            .uint(BigUInt(UInt64(recoveryID))), .uint(signature.r), .uint(signature.s),
        ]).encoded
        return SignedTransaction(
            chainID: revoke.chain.id, raw: raw, encoded: Hex.encode(raw, prefix: true),
            id: Hex.encode(Hash.keccak256(raw), prefix: true)
        )
    }
}

/// Etapa 2 do plano: a transacao tipo 4 da conta para ela mesma, com a tupla da etapa 1.
public struct EVMRevokeTransactionStep: SignableTransaction {
    public let revoke: EVMDelegationRevoke
    let slot: EVMRevokeSlot

    public var chain: Chain { revoke.chain }

    /// Os bytes que vao ao keccak, ja com a tupla assinada, e so se o decodificador le neles exatamente a remocao.
    /// Vazio antes da etapa 1.
    public var signingPayload: [UInt8] {
        guard let authorization = slot.load() else { return [] }
        let payload = revoke.fields(authorization).signingPayload
        guard let decoded = try? EVMDelegationRevokeCheck.unsigned(payload, chain: revoke.chain, account: revoke.account),
              decoded == EVMDelegationRevokeCheck.Decoded(revoke)
        else { return [] }
        return payload
    }

    /// A mesma transacao com uma assinatura de autorizacao de enfeite, para a conferencia antes do PIN ler a forma dos
    /// bytes (tudo menos quem assinou a tupla, que ainda nao existe).
    var previewPayload: [UInt8] {
        revoke.fields(EVMSetCodeSignature(yParity: 0, r: 1, s: 1)).signingPayload
    }

    public var signingRequests: [SigningRequest] {
        let payload = signingPayload
        guard !payload.isEmpty else { return [] }
        return [SigningRequest(
            path: revoke.account.path, curve: .secp256k1, scheme: .ecdsaRecoverable,
            payload: Hash.keccak256(payload), expectedPublicKey: revoke.account.publicKey
        )]
    }

    public func assemble(with signatures: [ProducedSignature]) throws -> SignedTransaction {
        let payload = signingPayload
        guard signatures.count == 1, !payload.isEmpty, let authorization = slot.load() else { throw SigningError.wrongSignatureCount }
        let (r, s, recoveryID) = try EVMSignature.check(signatures[0], digest: Hash.keccak256(payload), publicKey: revoke.account.publicKey)
        let raw = revoke.fields(authorization).signed(EVMSetCodeSignature(yParity: recoveryID, r: BigUInt(bigEndian: r), s: BigUInt(bigEndian: s)))
        // Os bytes prontos voltam pelo decodificador antes de sair do assinador.
        guard let decoded = try? EVMDelegationRevokeCheck.signed(raw, chain: revoke.chain, account: revoke.account),
              decoded == EVMDelegationRevokeCheck.Decoded(revoke)
        else { throw SigningError.malformedSignature }
        return SignedTransaction(
            chainID: revoke.chain.id, raw: raw, encoded: Hex.encode(raw, prefix: true),
            id: Hex.encode(Hash.keccak256(raw), prefix: true)
        )
    }
}

/// O conferidor da remocao: decodifica os bytes e exige a forma exata. E o equivalente, para esta operacao, do
/// `EVMCallGuard` (que continua recusando tipo 4) e do `PlanIntentCheck`.
public enum EVMDelegationRevokeCheck {
    public enum Mismatch: Error, Equatable, Sendable {
        case notRevokePlan
        case wrongChain
        case wrongAccount
        /// Nao comeca com 0x04 (ou 0x05), ou o RLP nao e canonico.
        case malformed
        case wrongFieldCount
        case wrongDestination
        case hasValue
        case hasData
        case hasAccessList
        /// Nenhuma tupla, ou mais de uma.
        case authorizationCount
        case authorizationChain
        case authorizationAddress
        case authorizationNonce
        case highS
        case wrongSigner
        case feeOutOfBounds
        case gasOutOfBounds
        case nonceOutOfRange
    }

    /// O que os bytes dizem, alem do que e fixo.
    public struct Decoded: Sendable, Equatable {
        public let chainID: UInt64
        public let account: EVMAddress
        public let nonce: UInt64
        public let maxPriorityFeePerGas: BigUInt
        public let maxFeePerGas: BigUInt
        public let gasLimit: UInt64

        init(chainID: UInt64, account: EVMAddress, nonce: UInt64, maxPriorityFeePerGas: BigUInt, maxFeePerGas: BigUInt, gasLimit: UInt64) {
            self.chainID = chainID
            self.account = account
            self.nonce = nonce
            self.maxPriorityFeePerGas = maxPriorityFeePerGas
            self.maxFeePerGas = maxFeePerGas
            self.gasLimit = gasLimit
        }

        init(_ revoke: EVMDelegationRevoke) {
            self.init(chainID: revoke.chainID, account: revoke.account.address, nonce: revoke.nonce,
                      maxPriorityFeePerGas: revoke.maxPriorityFeePerGas, maxFeePerGas: revoke.maxFeePerGas, gasLimit: revoke.gasLimit)
        }
    }

    // MARK: Autorizacao

    /// A mensagem da autorizacao: exatamente `0x05 || rlp([chainId da rede, vinte zeros, nonce da transacao + 1])`.
    public static func authorization(_ payload: [UInt8], chain: Chain, transactionNonce: UInt64) throws {
        guard let id = chain.evmChainID, id != 0, EVMRevokeAuthorization.supports(chain) else { throw Mismatch.wrongChain }
        guard payload.first == EVMSetCodeFields.magic, case .list(let items)? = try? StrictRLP.decode(Array(payload.dropFirst())) else {
            throw Mismatch.malformed
        }
        guard items.count == 3 else { throw Mismatch.wrongFieldCount }
        guard try integer(items[0]) == BigUInt(id) else { throw Mismatch.authorizationChain }
        guard case .bytes(let address) = items[1], address.count == 20, address.allSatisfy({ $0 == 0 }) else { throw Mismatch.authorizationAddress }
        guard transactionNonce < UInt64.max - 1, try integer(items[2]) == BigUInt(transactionNonce + 1) else { throw Mismatch.authorizationNonce }
    }

    // MARK: Transacao

    /// Os bytes que a transacao assina (`0x04 || rlp` de dez campos), com a tupla ja assinada pela conta.
    public static func unsigned(_ payload: [UInt8], chain: Chain, account: EVMAccount) throws -> Decoded {
        let items = try fields(payload, count: 10)
        return try shape(items, chain: chain, account: account, authoritySigned: true)
    }

    /// A transacao pronta (`0x04 || rlp` de treze campos): a forma, a tupla assinada pela conta e a transacao assinada
    /// pela conta, as duas com `s` baixo.
    public static func signed(_ raw: [UInt8], chain: Chain, account: EVMAccount) throws -> Decoded {
        let items = try fields(raw, count: 13)
        let decoded = try shape(Array(items.prefix(10)), chain: chain, account: account, authoritySigned: true)
        let unsignedPayload = [EVMSetCodeFields.transactionType] + RLP.list(Array(items.prefix(10))).encoded
        try signature(Array(items.suffix(3)), over: unsignedPayload, by: account)
        return decoded
    }

    /// O plano e a remocao desta conta nesta rede, e mais nada? Conferido pelo app antes de mostrar a revisao e de novo
    /// antes de pedir o PIN ou o rosto. Decodifica os bytes da mensagem de autorizacao (que ja existem) e os da
    /// transacao com a tupla ainda sem assinatura (a assinatura da tupla so nasce no assinador, e ali os bytes finais
    /// passam de novo por `unsigned` e `signed`).
    @discardableResult
    public static func plan(_ plan: SigningPlan, chain: Chain, owner: String) throws -> Decoded {
        guard plan.chain.id == chain.id, plan.review.kind == .removeDelegation, plan.review.transactionCount == 1,
              plan.review.recipient == nil, plan.review.outgoing == nil, plan.review.incomingMinimum == nil,
              plan.transactions.count == 2,
              let first = plan.transactions[0] as? EVMRevokeAuthorizationStep,
              let second = plan.transactions[1] as? EVMRevokeTransactionStep,
              first.revoke == second.revoke, first.slot === second.slot, first.revoke.chain.id == chain.id
        else { throw Mismatch.notRevokePlan }
        let revoke = first.revoke
        guard Address.sameRecipient(revoke.account.address.checksummed, owner, chain: chain) else { throw Mismatch.wrongAccount }
        let message = try revoke.authorizationPayload()
        try authorization(message, chain: chain, transactionNonce: revoke.nonce)
        guard first.signingRequests.count == 1, first.signingRequests[0].payload == Hash.keccak256(message),
              first.signingRequests[0].expectedPublicKey == revoke.account.publicKey
        else { throw Mismatch.notRevokePlan }
        let decoded = try shape(try fields(second.previewPayload, count: 10), chain: chain, account: revoke.account, authoritySigned: false)
        guard decoded == Decoded(revoke) else { throw Mismatch.notRevokePlan }
        return decoded
    }

    // MARK: Leitura

    static func fields(_ bytes: [UInt8], count: Int) throws -> [RLP] {
        guard bytes.first == EVMSetCodeFields.transactionType, case .list(let items)? = try? StrictRLP.decode(Array(bytes.dropFirst())) else {
            throw Mismatch.malformed
        }
        guard items.count == count else { throw Mismatch.wrongFieldCount }
        return items
    }

    /// Os dez campos, um por um. `authoritySigned`: a tupla ja tem a assinatura da conta (so a previa de antes do PIN
    /// passa sem).
    static func shape(_ items: [RLP], chain: Chain, account: EVMAccount, authoritySigned: Bool) throws -> Decoded {
        guard items.count == 10 else { throw Mismatch.wrongFieldCount }
        guard let id = chain.evmChainID, id != 0, EVMRevokeAuthorization.supports(chain), let profile = EVMFeeProfile.for(chain) else {
            throw Mismatch.wrongChain
        }
        guard try integer(items[0]) == BigUInt(id) else { throw Mismatch.wrongChain }
        guard let nonce = try integer(items[1]).uint64, nonce < UInt64.max - 1 else { throw Mismatch.nonceOutOfRange }
        let tip = try integer(items[2])
        let maxFee = try integer(items[3])
        guard tip <= maxFee, !maxFee.isZero, maxFee <= profile.maxFeeCeiling, tip <= profile.maxPriorityFee else { throw Mismatch.feeOutOfBounds }
        guard let gas = try integer(items[4]).uint64, gas >= EVMDelegationRevoke.intrinsicGas, gas <= EVMDelegationRevoke.maxGasLimit else {
            throw Mismatch.gasOutOfBounds
        }
        guard case .bytes(let to) = items[5], to == account.address.bytes else { throw Mismatch.wrongDestination }
        guard case .bytes(let value) = items[6], value.isEmpty else { throw Mismatch.hasValue }
        guard case .bytes(let data) = items[7], data.isEmpty else { throw Mismatch.hasData }
        guard case .list(let access) = items[8], access.isEmpty else { throw Mismatch.hasAccessList }
        guard case .list(let list) = items[9], list.count == 1, case .list(let tuple) = list[0] else { throw Mismatch.authorizationCount }
        guard tuple.count == 6 else { throw Mismatch.wrongFieldCount }
        guard try integer(tuple[0]) == BigUInt(id) else { throw Mismatch.authorizationChain }
        guard case .bytes(let delegate) = tuple[1], delegate.count == 20, delegate.allSatisfy({ $0 == 0 }) else { throw Mismatch.authorizationAddress }
        guard try integer(tuple[2]) == BigUInt(nonce + 1) else { throw Mismatch.authorizationNonce }
        if authoritySigned {
            let message = EVMSetCodeFields.authorizationPayload(chainID: BigUInt(id), address: delegate, nonce: BigUInt(nonce + 1))
            try signature(Array(tuple.suffix(3)), over: message, by: account)
        } else {
            _ = try (integer(tuple[3]), integer(tuple[4]), integer(tuple[5]))
        }
        return Decoded(chainID: id, account: account.address, nonce: nonce, maxPriorityFeePerGas: tip, maxFeePerGas: maxFee, gasLimit: gas)
    }

    /// `[y_parity, r, s]` e a assinatura da conta sobre `payload`, com `s` baixo.
    static func signature(_ items: [RLP], over payload: [UInt8], by account: EVMAccount) throws {
        guard items.count == 3 else { throw Mismatch.wrongFieldCount }
        let parity = try integer(items[0])
        let r = try integer(items[1])
        let s = try integer(items[2])
        guard let y = parity.uint64, y <= 1, !r.isZero, !s.isZero else { throw Mismatch.wrongSigner }
        guard s <= EVMSignature.halfOrder else { throw Mismatch.highS }
        guard let rBytes = r.bigEndianBytes(padTo: 32), let sBytes = s.bigEndianBytes(padTo: 32),
              let recovered = try? Secp256k1.recover(digest: Hash.keccak256(payload), compact: rBytes + sBytes, recoveryID: UInt8(y), compressed: true),
              recovered == account.publicKey
        else { throw Mismatch.wrongSigner }
    }

    /// Inteiro RLP canonico: sem zero a esquerda (o zero e a string vazia).
    static func integer(_ item: RLP) throws -> BigUInt {
        guard case .bytes(let bytes) = item, bytes.first != 0, bytes.count <= 32 else { throw Mismatch.malformed }
        return BigUInt(bigEndian: bytes)
    }
}

/// Leitura RLP estrita, so para o conferidor da remocao reler os bytes que a propria carteira montou: tamanho minimo
/// em cada prefixo, byte unico abaixo de 0x80 sem prefixo, nada sobrando no fim, profundidade limitada.
enum StrictRLP {
    struct Malformed: Error {}

    static func decode(_ bytes: [UInt8]) throws -> RLP {
        var index = 0
        let item = try item(bytes, &index, end: bytes.count, depth: 0)
        guard index == bytes.count else { throw Malformed() }
        return item
    }

    private static func item(_ bytes: [UInt8], _ index: inout Int, end: Int, depth: Int) throws -> RLP {
        guard index < end, depth <= 4 else { throw Malformed() }
        let prefix = bytes[index]
        index += 1
        switch prefix {
        case 0x00...0x7f:
            return .bytes([prefix])
        case 0x80...0xb7:
            let content = try take(bytes, &index, end: end, count: Int(prefix - 0x80))
            if content.count == 1, content[0] < 0x80 { throw Malformed() }
            return .bytes(content)
        case 0xb8...0xbf:
            let count = try length(bytes, &index, end: end, size: Int(prefix - 0xb7))
            return .bytes(try take(bytes, &index, end: end, count: count))
        case 0xc0...0xf7:
            return .list(try list(bytes, &index, end: end, count: Int(prefix - 0xc0), depth: depth))
        default:
            let count = try length(bytes, &index, end: end, size: Int(prefix - 0xf7))
            return .list(try list(bytes, &index, end: end, count: count, depth: depth))
        }
    }

    private static func list(_ bytes: [UInt8], _ index: inout Int, end: Int, count: Int, depth: Int) throws -> [RLP] {
        guard count <= end - index else { throw Malformed() }
        let stop = index + count
        var items = [RLP]()
        while index < stop { items.append(try item(bytes, &index, end: stop, depth: depth + 1)) }
        guard index == stop else { throw Malformed() }
        return items
    }

    /// O tamanho longo: sem zero a esquerda e nunca abaixo de 56 (que caberia no prefixo curto).
    private static func length(_ bytes: [UInt8], _ index: inout Int, end: Int, size: Int) throws -> Int {
        let raw = try take(bytes, &index, end: end, count: size)
        guard raw.first != 0, raw.count <= 4 else { throw Malformed() }
        let count = raw.reduce(0) { $0 << 8 | Int($1) }
        guard count >= 56 else { throw Malformed() }
        return count
    }

    private static func take(_ bytes: [UInt8], _ index: inout Int, end: Int, count: Int) throws -> [UInt8] {
        guard count >= 0, count <= end - index else { throw Malformed() }
        defer { index += count }
        return Array(bytes[index..<(index + count)])
    }
}

extension EVMDelegationRevokeCheck {
    /// A tupla de dentro dos bytes ja assinados (`0x04 || rlp` de treze campos), nos nomes do JSON-RPC
    /// (`authorizationList`), para a simulacao de antes da transmissao: a simulada e exatamente a que sai (revisao de
    /// 08/12/2026, B5). Nil se os bytes nao tiverem exatamente uma tupla.
    public static func signedAuthorization(_ raw: [UInt8]) -> [String: String]? {
        guard let items = try? fields(raw, count: 13), case .list(let list) = items[9], list.count == 1, case .list(let tuple) = list[0],
              tuple.count == 6, case .bytes(let address) = tuple[1], address.count == 20,
              let chain = try? integer(tuple[0]), let nonce = try? integer(tuple[2]), let parity = try? integer(tuple[3]),
              let r = try? integer(tuple[4]), let s = try? integer(tuple[5]) else { return nil }
        return [
            "chainId": chain.hexString, "address": Hex.encode(address, prefix: true), "nonce": nonce.hexString,
            "yParity": parity.hexString, "r": r.hexString, "s": s.hexString,
        ]
    }
}

extension EVMRevokeTransactionStep {
    /// A tupla assinada, nos nomes do JSON-RPC (`authorizationList`), para a simulacao de antes da transmissao. Nil
    /// antes da etapa 1.
    public var signedAuthorization: [String: String]? {
        guard let signature = slot.load() else { return nil }
        return [
            "chainId": BigUInt(revoke.chainID).hexString, "address": Hex.encode(EVMAddress.zero.bytes, prefix: true),
            "nonce": BigUInt(revoke.authorizationNonce).hexString, "yParity": BigUInt(UInt64(signature.yParity)).hexString,
            "r": signature.r.hexString, "s": signature.s.hexString,
        ]
    }
}

/// Os textos fixos da remocao, iguais no iPhone e no Android.
public enum EVMDelegationRevokeText {
    public static var title: String { kitText("Remover contrato desta conta") }
    /// O aviso fixo da revisao.
    public static var leakWarning: String {
        kitText("Se você não instalou este contrato, a senha da carteira vazou. Remover não basta: quem tem a senha instala de novo. Mova o saldo para uma carteira nova.")
    }
    public static var removed: String { kitText("Contrato removido desta conta.") }
    public static var stillInstalled: String {
        kitText("A rede confirmou, mas a conta continua com um contrato instalado. Se você não o instalou, a senha da carteira vazou: mova o saldo para outra carteira.")
    }
    /// O que a remocao nao desfaz (revisao de 08/12/2026, M2): na revisao e no resultado.
    public static var storageNote: String {
        kitText("Remover não apaga o que o contrato gravou na conta. Se o mesmo contrato, ou outro que use os mesmos dados, for instalado de novo, chaves e permissões antigas podem voltar a valer.")
    }
    /// A conta tem OUTRO contrato depois da remocao confirmada: alguem instalou de novo (M1).
    public static func reinstalled(_ delegate: String) -> String {
        kitText("A rede confirmou, mas a conta tem outro contrato instalado agora, \(delegate). Se você não o instalou, a senha da carteira vazou: mova o saldo para outra carteira.")
    }
    /// Os operadores ainda mostram o contrato antigo logo depois do recibo: leitura atrasada, e o app le de novo (M1).
    public static var stillReading: String { kitText("Conferindo se a rede já mostra a conta sem o contrato.") }
    /// Na Ethereum, a rota privada recusou e a transacao saiu pela publica (B2).
    public static var publicRoute: String { kitText("Enviada pela rota pública.") }
    /// Nenhum operador fez a simulacao que confere a tupla antes do envio (M3).
    public static var notSimulated: String { kitText("Os operadores desta rede não simularam a remoção antes do envio.") }
    /// O recibo confirmou e as leituras do codigo da conta se esgotaram ainda com o contrato antigo (B9, revisao final de
    /// 08/12/2026): nao e "a rede ainda nao confirmou".
    public static var confirmedNotShown: String {
        kitText("A rede confirmou, mas os operadores ainda não mostram a conta sem o contrato. Confira de novo daqui a pouco.")
    }
    /// O contrato esta numa rede em que o app nao monta a remocao (M1): sem botao, com o porque e o que fazer.
    public static var unsupportedChain: String {
        kitText("Esta rede ainda não aceita a remoção pelo app. Remova pela carteira que instalou o contrato.")
    }
    public static var coldUnsupported: String {
        kitText("A Escalibur Cold não assina a remoção. Remova pela carteira que instalou o contrato.")
    }
}

extension EVMPlanner {
    // MARK: Remocao da delegacao EIP-7702

    /// O plano da remocao. `delegate`: o contrato instalado, lido em dois operadores (nil: a conta nao tem delegacao, e
    /// nada e montado). `state`: nonce pendente de duas fontes, taxas, gas e saldo. `minedNonce`: o nonce ja minerado,
    /// de dois operadores. O nonce so vale com a fila deste aparelho vazia, as fontes iguais e nada pendente na rede
    /// (pendente igual ao minerado): com uma transacao da conta na frente, o nonce + 1 da autorizacao estaria errado
    /// quando a rede a conferisse, e a remocao confirmaria sem remover.
    public static func planDelegationRevoke(
        walletID: UUID, account: EVMAccount, chain: Chain, delegate: EVMAddress?, state: EVMNetworkState, minedNonce: UInt64,
        gasEstimated: Bool, speed: EVMFeeSpeed = .normal, now: Date = .now
    ) throws -> SigningPlan {
        guard chain.family == .evm else { throw EVMPlanError.notEVMChain }
        guard EVMRevokeAuthorization.supports(chain) else { throw EVMDelegationRevokeError.networkWithoutSetCode }
        guard state.chain.id == chain.id else { throw EVMPlanError.chainMismatch }
        guard let delegate else { throw EVMDelegationRevokeError.accountNotDelegated }
        guard state.localNextNonce == nil, state.localPendingCount == 0 else { throw EVMDelegationRevokeError.nonceQueueBusy }
        guard state.pendingNonces.count >= 2, let nonce = state.pendingNonces.first else { throw EVMPlanError.nonceNeedsTwoSources }
        guard state.pendingNonces.allSatisfy({ $0 == nonce }) else { throw EVMDelegationRevokeError.nonceSourcesDisagree }
        guard nonce >= minedNonce else { throw EVMDelegationRevokeError.nonceSourcesDisagree }
        guard nonce == minedNonce else { throw EVMDelegationRevokeError.nonceQueueBusy }
        // O intrinseco e o piso: uma estimativa abaixo dele e de um no que ignorou a autorizacao.
        guard state.gasEstimate >= EVMDelegationRevoke.intrinsicGas else { throw EVMPlanError.invalidGasEstimate }

        let quote = try EVMFeeCalculator.quote(chain: chain, state: state, speed: speed, format: .eip1559, plainTransfer: false)
        guard case .eip1559(let tip, let maxFee) = quote.fee else { throw EVMPlanError.legacyNotSupported }
        try requireNative(quote.maxCost, state: state)

        let revoke = try EVMDelegationRevoke(
            chain: chain, account: account, nonce: nonce, maxPriorityFeePerGas: tip, maxFeePerGas: maxFee, gasLimit: quote.gasLimit
        )
        let slot = EVMRevokeSlot()
        var lines: [PlanReview.Line] = [
            .init(kitText("Rede"), chain.name),
            .init(kitText("Conta"), account.address.checksummed, verbatim: true),
            .init(kitText("Contrato instalado"), delegate.checksummed, verbatim: true),
            .init(kitText("O que esta transação faz"), kitText("Tira o contrato da conta nesta rede. Não move saldo.")),
        ] + feeLines(chain: chain, quote: quote, count: 1)
        if !gasEstimated {
            lines.append(.init(kitText("Gás"), kitText("Calculado pela regra da rede, com folga. Os operadores não simularam esta transação.")))
        }
        lines.append(.init(kitText("Nonce"), "\(nonce)"))
        let review = PlanReview(kind: .removeDelegation, title: EVMDelegationRevokeText.title, lines: lines, transactionCount: 1)
        let plan = SigningPlan(
            walletID: walletID, chain: chain, review: review,
            transactions: [EVMRevokeAuthorizationStep(revoke: revoke, slot: slot), EVMRevokeTransactionStep(revoke: revoke, slot: slot)],
            createdAt: now
        )
        // O plano pronto volta pelo conferidor, que decodifica os bytes.
        try EVMDelegationRevokeCheck.plan(plan, chain: chain, owner: account.address.checksummed)
        return plan
    }
}
