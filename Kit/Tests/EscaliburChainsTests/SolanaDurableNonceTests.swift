import Foundation
import Testing
@testable import EscaliburChains
import EscaliburCore

/// O nonce duravel da propria Escalibur (Solana pela Escalibur Cold): a conta derivada do dono, a unica forma de
/// `AdvanceNonceAccount` que o verificador aceita, e o "Preparar Solana" exato. Fora da politica da fria, tudo continua
/// recusado.
@Suite("Solana: nonce duravel da Escalibur Cold")
struct SolanaDurableNonceTests {
    typealias V = SolanaVerifierTests

    static func verify(_ instructions: [SolanaInstruction], use: SolanaDurableNonceUse?, recipients: Set<SolanaPublicKey> = []) throws -> SolanaVerifiedMessage {
        try SolanaMessageVerifier.verify(try V.message(instructions), policy: SolanaVerificationPolicy(
            owner: V.owner, allowedPrograms: [.system, .computeBudget], allowedRecipients: recipients, durableNonce: use
        ))
    }

    @Test("A conta de nonce e o createWithSeed do dono com a semente da Escalibur; muda com o dono")
    func address() {
        let expected = Hash.sha256(V.owner.bytes + Array("escalibur-nonce-1".utf8) + SolanaProgramID.system.bytes)
        #expect(SolanaDurableNonce.address(owner: V.owner).bytes == expected)
        #expect(SolanaDurableNonce.address(owner: V.stranger) != SolanaDurableNonce.address(owner: V.owner))
    }

    @Test("Envio da fria: o AdvanceNonce exato na primeira instrucao passa so com a politica da fria")
    func advance() throws {
        let transfer = SolanaSystemInstruction.transfer(from: V.owner, to: V.stranger, lamports: 1_000)
        let verified = try Self.verify([SolanaDurableNonce.advance(owner: V.owner), transfer], use: .advance, recipients: [V.stranger])
        #expect(verified.actions.first == .advanceEscaliburNonce(SolanaDurableNonce.address(owner: V.owner)))
        // Sem a politica da fria: recusa, como sempre.
        #expect(throws: SolanaVerificationError.durableNonceFirstInstruction) {
            try Self.verify([SolanaDurableNonce.advance(owner: V.owner), transfer], use: nil, recipients: [V.stranger])
        }
        // Fora da primeira posicao: recusa.
        #expect(throws: SolanaVerificationError.durableNonce) {
            try Self.verify([transfer, SolanaDurableNonce.advance(owner: V.owner)], use: .advance, recipients: [V.stranger])
        }
        // A conta de nonce de outro (o nonce que um drenador guardaria): recusa.
        let alheio = SolanaInstruction(
            programID: SolanaProgramID.system,
            accounts: [V.w(SolanaDurableNonce.address(owner: V.stranger)), V.r(SolanaDurableNonce.recentBlockhashesSysvar), V.signer],
            data: UInt32(4).littleEndianByteArray
        )
        #expect(throws: SolanaVerificationError.durableNonceFirstInstruction) { try Self.verify([alheio, transfer], use: .advance, recipients: [V.stranger]) }
        // A politica do "Preparar" nao deixa avancar.
        #expect(throws: SolanaVerificationError.self) { try Self.verify([SolanaDurableNonce.advance(owner: V.owner), transfer], use: .prepare, recipients: [V.stranger]) }
    }

    @Test("Preparar Solana: so as duas instrucoes exatas, com aluguel ate o teto; qualquer extra recusa")
    func prepare() throws {
        let instructions = SolanaDurableNonce.prepareInstructions(owner: V.owner, lamports: 1_447_680)
        let verified = try Self.verify(instructions, use: .prepare)
        let nonce = SolanaDurableNonce.address(owner: V.owner)
        #expect(verified.actions == [.prepareEscaliburNonce(nonce, lamports: 1_447_680), .prepareEscaliburNonce(nonce, lamports: nil)])
        // Sem a politica: o System recusa criar conta.
        #expect(throws: SolanaVerificationError.self) { try Self.verify(instructions, use: nil) }
        // Uma transferencia junto, so uma das duas, ou aluguel acima do teto: recusa.
        let transfer = SolanaSystemInstruction.transfer(from: V.owner, to: V.stranger, lamports: 1)
        #expect(throws: SolanaVerificationError.self) { try Self.verify(instructions + [transfer], use: .prepare, recipients: [V.stranger]) }
        #expect(throws: SolanaVerificationError.self) { try Self.verify([instructions[0]], use: .prepare) }
        let caro = SolanaDurableNonce.prepareInstructions(owner: V.owner, lamports: SolanaDurableNonce.maximumRentLamports + 1)
        #expect(throws: SolanaVerificationError.self) { try Self.verify(caro, use: .prepare) }
        // Com a autoridade de outro: recusa.
        let outraAutoridade = SolanaInstruction(programID: SolanaProgramID.system, accounts: instructions[1].accounts,
                                                data: UInt32(6).littleEndianByteArray + V.stranger.bytes)
        #expect(throws: SolanaVerificationError.self) { try Self.verify([instructions[0], outraAutoridade], use: .prepare) }
    }

    @Test("Preparar com a conta ja com saldo: Transfer opcional antes, AllocateWithSeed e Initialize por ultimo; o resto recusa")
    func prepareOccupied() throws {
        let nonce = SolanaDurableNonce.address(owner: V.owner)
        let completa = SolanaDurableNonce.prepareOccupiedInstructions(owner: V.owner, topUp: 1_447_679)
        #expect(try Self.verify(completa, use: .prepare).actions
            == [.prepareEscaliburNonce(nonce, lamports: 1_447_679), .prepareEscaliburNonce(nonce, lamports: nil), .prepareEscaliburNonce(nonce, lamports: nil)])
        let semDeposito = SolanaDurableNonce.prepareOccupiedInstructions(owner: V.owner, topUp: 0)
        #expect(semDeposito.count == 2)
        #expect(try Self.verify(semDeposito, use: .prepare).actions == [.prepareEscaliburNonce(nonce, lamports: nil), .prepareEscaliburNonce(nonce, lamports: nil)])
        let (allocate, initialize) = (completa[1], completa[2])
        // Transfer depois do Allocate, Initialize fora do fim, Transfer acima do teto, Transfer para outra conta: recusa.
        #expect(throws: SolanaVerificationError.self) { try Self.verify([allocate, completa[0], initialize], use: .prepare) }
        #expect(throws: SolanaVerificationError.self) { try Self.verify([initialize, allocate], use: .prepare) }
        let caro = SolanaSystemInstruction.transfer(from: V.owner, to: nonce, lamports: SolanaDurableNonce.maximumRentLamports + 1)
        #expect(throws: SolanaVerificationError.self) { try Self.verify([caro, allocate, initialize], use: .prepare) }
        let outro = SolanaSystemInstruction.transfer(from: V.owner, to: V.stranger, lamports: 1)
        #expect(throws: SolanaVerificationError.self) { try Self.verify([outro, allocate, initialize], use: .prepare, recipients: [V.stranger]) }
        // Create e Allocate juntos, ou um AssignWithSeed: recusa.
        let create = SolanaDurableNonce.prepareInstructions(owner: V.owner, lamports: 1_447_680)[0]
        #expect(throws: SolanaVerificationError.self) { try Self.verify([create, allocate, initialize], use: .prepare) }
        let assign = SolanaInstruction(programID: SolanaProgramID.system, accounts: allocate.accounts,
                                       data: UInt32(10).littleEndianByteArray + Array(allocate.data.dropFirst(4)))
        #expect(throws: SolanaVerificationError.self) { try Self.verify([assign, initialize], use: .prepare) }
        // Allocate com outro tamanho: recusa.
        var outroTamanho = allocate.data
        outroTamanho[outroTamanho.count - 40] = 81
        let alocaOutro = SolanaInstruction(programID: SolanaProgramID.system, accounts: allocate.accounts, data: outroTamanho)
        #expect(throws: SolanaVerificationError.self) { try Self.verify([alocaOutro, initialize], use: .prepare) }
    }

    @Test("A conta lida da rede: so a iniciada, com o dono como autoridade, da o nonce da transacao")
    func state() throws {
        let value = [UInt8](repeating: 0x5A, count: 32)
        func data(version: UInt32 = 1, state: UInt32 = 1, authority: SolanaPublicKey = V.owner) -> [UInt8] {
            version.littleEndianByteArray + state.littleEndianByteArray + authority.bytes + value + UInt64(5_000).littleEndianByteArray
        }
        #expect(try SolanaDurableNonce.state(data(), owner: V.owner).nonce == (try SolanaBlockhash(bytes: value)))
        #expect(throws: SolanaDurableNonce.Problem.otherAuthority) { try SolanaDurableNonce.state(data(authority: V.stranger), owner: V.owner) }
        #expect(throws: SolanaDurableNonce.Problem.notInitialized) { try SolanaDurableNonce.state(data(state: 0), owner: V.owner) }
        #expect(throws: SolanaDurableNonce.Problem.malformed) { try SolanaDurableNonce.state(Array(data().dropLast()), owner: V.owner) }
    }
}
