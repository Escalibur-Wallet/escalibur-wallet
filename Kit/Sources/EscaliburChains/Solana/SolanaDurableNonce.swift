import EscaliburCore
import Foundation

/// A conta de nonce da Escalibur de uma carteira, lida da rede.
public enum SolanaEscaliburNonce: Sendable, Equatable {
    /// Ainda nao criada: o primeiro envio pela Escalibur Cold pede o "Preparar a Solana".
    case missing
    /// O endereco ja recebeu SOL de alguem (conta do System Program, sem dados): o "Preparar a Solana" usa esse saldo, so
    /// completa o que faltar para o minimo e aloca a conta (`prepareOccupiedInstructions`).
    case funded(lamports: UInt64)
    /// Pronta: o valor guardado, que vai no lugar do blockhash recente.
    case ready(SolanaBlockhash)
}

/// O nonce duravel da propria Escalibur, para a Solana assinada na Escalibur Cold.
///
/// A transacao da Solana vale so enquanto o blockhash recente vale (uns 60 a 90 s), e a revisao no aparelho, a passphrase so
/// la e a leitura do QR passam disso. Com um nonce duravel a transacao nao vence: o "blockhash" dela e o valor guardado numa
/// conta de nonce, e a primeira instrucao avanca esse valor (a mesma transacao nunca entra duas vezes).
///
/// O nonce duravel e tambem a tatica dos drenadores (uma transacao assinada hoje que alguem guarda e transmite quando
/// quiser), e por isso o verificador recusa `AdvanceNonceAccount` em qualquer outra forma. A exata que passa:
/// - a conta de nonce e a desta carteira, e so ela: o endereco derivado da propria conta com a semente fixa da Escalibur
///   (`createWithSeed(dono, "escalibur-nonce-1", System Program)`), que ninguem mais cria;
/// - a autoridade do nonce e o proprio dono (so ele avanca ou retira);
/// - o `AdvanceNonceAccount` e a primeira instrucao, com as contas [nonce, RecentBlockhashes, dono].
///
/// Criar a conta ("Preparar Solana") e uma transacao so, uma vez por conta: `CreateAccountWithSeed` (o dono paga e e a
/// base, 80 bytes, dono do programa = System) e `InitializeNonceAccount` (autoridade = o dono). Ela ainda usa blockhash
/// recente: o dono tem uns 60 a 90 s entre encostar e ler o QR, e se passar, monta de novo. O aluguel (uns 0,0015 SOL) fica
/// na conta de nonce, que continua desta carteira: a Escalibur Cold recusa `WithdrawNonceAccount` (como `Authorize` e
/// `Upgrade`), e por ela o valor nao volta.
public enum SolanaDurableNonce {
    public static let seed = "escalibur-nonce-1"
    /// O tamanho da conta de nonce (`nonce::State::size()`).
    public static let accountSize: UInt64 = 80
    public static let recentBlockhashesSysvar = SolanaPublicKey(constant: "SysvarRecentB1ockHashes11111111111111111111")
    public static let rentSysvar = SolanaPublicKey(constant: "SysvarRent111111111111111111111111111111111")

    static let createAccountWithSeedTag: UInt32 = 3
    static let advanceNonceTag: UInt32 = 4
    static let initializeNonceTag: UInt32 = 6
    static let allocateWithSeedTag: UInt32 = 9
    static let systemTransferTag: UInt32 = 2

    /// A conta de nonce desta carteira: SHA-256(dono || semente || System Program), o `Pubkey::create_with_seed`.
    public static func address(owner: SolanaPublicKey) -> SolanaPublicKey {
        // 32 bytes sempre: o construtor nao falha.
        try! SolanaPublicKey(bytes: Hash.sha256(owner.bytes + Array(seed.utf8) + SolanaProgramID.system.bytes))
    }

    /// As duas instrucoes do "Preparar Solana", na ordem. `lamports`: o minimo isento de aluguel para 80 bytes, lido da rede
    /// (`getMinimumBalanceForRentExemption(80)`).
    public static func prepareInstructions(owner: SolanaPublicKey, lamports: UInt64) -> [SolanaInstruction] {
        let nonce = address(owner: owner)
        let seedBytes = Array(seed.utf8)
        let create = SolanaInstruction(
            programID: SolanaProgramID.system,
            // `system_instruction::create_account_with_seed`: [de quem paga, a conta nova, a base], mesmo com a base igual a quem paga.
            accounts: [SolanaAccountMeta(owner, isSigner: true, isWritable: true), SolanaAccountMeta(nonce, isSigner: false, isWritable: true),
                       SolanaAccountMeta(owner, isSigner: true, isWritable: false)],
            data: createAccountWithSeedTag.littleEndianByteArray + owner.bytes + UInt64(seedBytes.count).littleEndianByteArray + seedBytes
                + lamports.littleEndianByteArray + accountSize.littleEndianByteArray + SolanaProgramID.system.bytes
        )
        let initialize = SolanaInstruction(
            programID: SolanaProgramID.system,
            accounts: [SolanaAccountMeta(nonce, isSigner: false, isWritable: true),
                       SolanaAccountMeta(recentBlockhashesSysvar, isSigner: false, isWritable: false),
                       SolanaAccountMeta(rentSysvar, isSigner: false, isWritable: false)],
            data: initializeNonceTag.littleEndianByteArray + owner.bytes
        )
        return [create, initialize]
    }

    /// O "Preparar a Solana" de uma conta de nonce que ja recebeu SOL de alguem (existe, dona do System Program, sem dados): o
    /// `CreateAccountWithSeed` falharia para sempre ("conta ja em uso"). Em vez dele, `Transfer` do dono para a conta so do
    /// que falta para o minimo isento de aluguel de 80 bytes (`topUp`, zero = sem Transfer), `AllocateWithSeed` (aloca 80
    /// bytes e atribui ao System Program, com o dono como base e a semente da Escalibur) e `InitializeNonceAccount` por ultimo.
    public static func prepareOccupiedInstructions(owner: SolanaPublicKey, topUp: UInt64) -> [SolanaInstruction] {
        let nonce = address(owner: owner)
        let seedBytes = Array(seed.utf8)
        var instructions = [SolanaInstruction]()
        if topUp > 0 { instructions.append(SolanaSystemInstruction.transfer(from: owner, to: nonce, lamports: topUp)) }
        instructions.append(SolanaInstruction(
            programID: SolanaProgramID.system,
            // `system_instruction::allocate_with_seed`: [a conta alocada, a base que assina].
            accounts: [SolanaAccountMeta(nonce, isSigner: false, isWritable: true), SolanaAccountMeta(owner, isSigner: true, isWritable: false)],
            data: allocateWithSeedTag.littleEndianByteArray + owner.bytes + UInt64(seedBytes.count).littleEndianByteArray + seedBytes
                + accountSize.littleEndianByteArray + SolanaProgramID.system.bytes
        ))
        instructions.append(prepareInstructions(owner: owner, lamports: 1)[1])
        return instructions
    }

    /// A primeira instrucao de toda transacao da fria na Solana: avanca o nonce desta carteira, com o dono como autoridade.
    public static func advance(owner: SolanaPublicKey) -> SolanaInstruction {
        SolanaInstruction(
            programID: SolanaProgramID.system,
            accounts: [SolanaAccountMeta(address(owner: owner), isSigner: false, isWritable: true),
                       SolanaAccountMeta(recentBlockhashesSysvar, isSigner: false, isWritable: false),
                       SolanaAccountMeta(owner, isSigner: true, isWritable: false)],
            data: advanceNonceTag.littleEndianByteArray
        )
    }

    /// O estado da conta de nonce lida da rede (`nonce::state::Versions`): versao (1 = atual), estado (1 = iniciada), a
    /// autoridade, o valor do nonce (o "blockhash" da transacao) e a taxa por assinatura.
    public struct State: Sendable, Equatable {
        public let authority: SolanaPublicKey
        public let nonce: SolanaBlockhash
    }

    public enum Problem: Error, Equatable, Sendable {
        case malformed
        case notInitialized
        /// A autoridade nao e o dono: outra pessoa avancaria (ou retiraria) o nonce desta conta.
        case otherAuthority
        /// O endereco tem dados que nao sao de uma conta de nonce, ou pertence a outro programa: nao ha como prepara-lo. (So
        /// SOL recebido, sem dados, nao e isto: e `SolanaEscaliburNonce.funded`, que o "Preparar" aproveita.)
        case occupied
    }

    /// Le a conta e exige a autoridade do dono. Qualquer outra coisa recusa: a transacao nao e montada.
    public static func state(_ data: [UInt8], owner: SolanaPublicKey) throws -> State {
        guard data.count == Int(accountSize) else { throw Problem.malformed }
        func u32(_ at: Int) -> UInt32 { data[at..<at + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) } }
        guard u32(0) == 1 else { throw Problem.malformed }
        guard u32(4) == 1 else { throw Problem.notInitialized }
        let authority = try SolanaPublicKey(bytes: Array(data[8..<40]))
        guard authority == owner else { throw Problem.otherAuthority }
        return State(authority: authority, nonce: try SolanaBlockhash(bytes: Array(data[40..<72])))
    }

    /// A unica forma de `AdvanceNonceAccount` que o verificador aceita (com a politica da fria): a primeira instrucao, com
    /// as contas [o nonce desta carteira, RecentBlockhashes, o dono].
    static func isEscaliburAdvance(_ data: [UInt8], accounts: [SolanaPublicKey], owner: SolanaPublicKey, isFirst: Bool) -> Bool {
        isFirst && data == advanceNonceTag.littleEndianByteArray
            && accounts == [address(owner: owner), recentBlockhashesSysvar, owner]
    }

    /// O "Preparar a Solana" inteiro, nas instrucoes do System Program da mensagem e na ordem: exatamente uma das duas formas
    /// que o app monta (e o aparelho aceita), com o valor livre ate o teto. Devolve, por instrucao, os lamports que ela leva
    /// do dono para a conta de nonce (o `CreateAccountWithSeed` ou o `Transfer`), ou nil se a sequencia nao e uma das duas:
    /// - conta nova: `CreateAccountWithSeed`, `InitializeNonceAccount`;
    /// - conta que ja recebeu SOL (`prepareOccupiedInstructions`): `Transfer` do dono para ela (opcional, antes),
    ///   `AllocateWithSeed`, `InitializeNonceAccount`. Sem `AssignWithSeed`, nunca.
    static func prepareAmounts(_ steps: [(data: [UInt8], accounts: [SolanaPublicKey])], owner: SolanaPublicKey,
                               maximumLamports: UInt64) -> [UInt64?]? {
        let nonce = address(owner: owner)
        let seedBytes = Array(seed.utf8)
        func u64(_ bytes: ArraySlice<UInt8>) -> UInt64 { bytes.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) } }
        func isInitialize(_ step: (data: [UInt8], accounts: [SolanaPublicKey])) -> Bool {
            step.data == initializeNonceTag.littleEndianByteArray + owner.bytes && step.accounts == [nonce, recentBlockhashesSysvar, rentSysvar]
        }
        // base = o dono, a semente da Escalibur, 80 bytes, dono do programa = System.
        let seeded = owner.bytes + UInt64(seedBytes.count).littleEndianByteArray + seedBytes
        let allocate = allocateWithSeedTag.littleEndianByteArray + seeded + accountSize.littleEndianByteArray + SolanaProgramID.system.bytes
        func isAllocate(_ step: (data: [UInt8], accounts: [SolanaPublicKey])) -> Bool {
            step.data == allocate && step.accounts == [nonce, owner]
        }
        func createLamports(_ step: (data: [UInt8], accounts: [SolanaPublicKey])) -> UInt64? {
            let head = createAccountWithSeedTag.littleEndianByteArray + seeded
            let data = step.data
            guard data.count == head.count + 8 + 8 + 32, Array(data.prefix(head.count)) == head, step.accounts == [owner, nonce, owner] else { return nil }
            let rest = Array(data.dropFirst(head.count))
            guard Array(rest[8..<16]) == accountSize.littleEndianByteArray, Array(rest[16..<48]) == SolanaProgramID.system.bytes else { return nil }
            return u64(rest[0..<8])
        }
        func transferLamports(_ step: (data: [UInt8], accounts: [SolanaPublicKey])) -> UInt64? {
            guard step.data.count == 12, Array(step.data.prefix(4)) == systemTransferTag.littleEndianByteArray, step.accounts == [owner, nonce] else { return nil }
            return u64(step.data[4..<12])
        }
        let inRange: (UInt64) -> Bool = { $0 > 0 && $0 <= maximumLamports }
        switch steps.count {
        case 2 where isInitialize(steps[1]):
            if let lamports = createLamports(steps[0]) { return inRange(lamports) ? [lamports, nil] : nil }
            return isAllocate(steps[0]) ? [nil, nil] : nil
        case 3 where isInitialize(steps[2]) && isAllocate(steps[1]):
            guard let lamports = transferLamports(steps[0]), inRange(lamports) else { return nil }
            return [lamports, nil, nil]
        default:
            return nil
        }
    }

    /// O aluguel isento de 80 bytes conhecido (1.447.680 lamports em 27/11/2026). Lido da rede em dois provedores, vale o
    /// maior se nao passar do dobro deste (`SolanaPlanError.nonceRentDisagreement`).
    public static let knownRentLamports: UInt64 = 1_447_680

    /// O teto do aluguel que o "Preparar Solana" aceita: 0,01 SOL (o de hoje e 1.447.680 lamports).
    public static let maximumRentLamports: UInt64 = 10_000_000
}
