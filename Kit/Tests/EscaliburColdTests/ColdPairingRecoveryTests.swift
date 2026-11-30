import EscaliburCore
import Foundation
import Testing
@testable import EscaliburCold

/// Um registro de pareamento falso: a chave do aparelho e `byte` repetido.
private func registro(_ byte: UInt8) throws -> ColdPairingRecord {
    ColdPairingRecord(deviceStaticPublicKey: [UInt8](repeating: byte, count: 32),
                      hostStaticPrivateKey: try SecureBytes.random(count: 32), credential: [byte, 0xC0])
}

private func chave(_ byte: UInt8) -> [UInt8] { [UInt8](repeating: byte, count: 32) }

@Suite("Carteira fria: conexao que ficou sem carteira no app")
struct ColdPairingRecoveryTests {
    @Test("Credencial guardada e sem carteira: e o aparelho por onde a tela de conectar retoma")
    func credencialSemCarteira() async throws {
        let credenciais = CredenciaisEmMemoria()
        try await credenciais.save(registro(0xA1))
        #expect(try await ColdPairingRecovery.orphanDevices(in: credenciais, walletDevices: []) == [chave(0xA1)])
    }

    @Test("Aparelho que ja tem carteira nao conta; sem credencial nenhuma, nada a retomar")
    func soOsSemCarteira() async throws {
        let credenciais = CredenciaisEmMemoria()
        #expect(try await ColdPairingRecovery.orphanDevices(in: credenciais, walletDevices: []).isEmpty)
        try await credenciais.save(registro(0xA1))
        try await credenciais.save(registro(0xB2))
        #expect(try await ColdPairingRecovery.orphanDevices(in: credenciais, walletDevices: [chave(0xA1)]) == [chave(0xB2)])
        #expect(try await ColdPairingRecovery.orphanDevices(in: credenciais, walletDevices: [chave(0xA1), chave(0xB2)]).isEmpty)
    }

    @Test("Recomecar a conexao apaga so a credencial daquele aparelho sem carteira; a de quem tem carteira e o registro ficam")
    func recomecarApagaSoACredencial() async throws {
        let credenciais = CredenciaisEmMemoria()
        try await credenciais.save(registro(0xA1))  // com carteira
        try await credenciais.save(registro(0xB2))  // sem carteira: a da tela
        try await credenciais.save(registro(0xC3))  // sem carteira: outro aparelho
        let registroDeToques = ColdTapLogStore()
        await registroDeToques.open()
        let carteira = UUID()
        let toque = ColdTapRecord(walletID: carteira, startedAt: Date(), duration: 1, purpose: .readAccounts, step: 1,
                                  outcome: .completed, counters: ColdTapCounters())
        try await registroDeToques.append(toque)

        let esquecidos = try await ColdPairingRecovery.forgetOrphans(in: credenciais, walletDevices: [chave(0xA1)], device: chave(0xB2))
        #expect(esquecidos == [chave(0xB2)])
        let ficaram = try await credenciais.pairingRecords().map(\.deviceStaticPublicKey)
        #expect(ficaram == [chave(0xA1), chave(0xC3)])
        #expect(try await registroDeToques.records().map(\.id) == [toque.id])
    }

    @Test("Estado 0 com credencial local, ao buscar as contas: a credencial sai e o pedido para em notPaired; parear segue")
    func naoConheceMaisEsteIPhone() async throws {
        let credenciais = CredenciaisEmMemoria()
        let guardado = try registro(0xA1)
        try await credenciais.save(guardado)
        try await credenciais.save(registro(0xB2))
        await #expect(throws: ColdError.notPaired) {
            try await ColdDevice.credentialRejected(guardado, allowPairing: false, credentials: credenciais)
        }
        #expect(try await credenciais.pairingRecords().map(\.deviceStaticPublicKey) == [chave(0xB2)])
        // No pareamento (Conectar de novo), o mesmo estado 0 nao e erro: a credencial velha sai e o codigo segue.
        try await credenciais.save(guardado)
        try await ColdDevice.credentialRejected(guardado, allowPairing: true, credentials: credenciais)
        #expect(try await credenciais.pairingRecords().map(\.deviceStaticPublicKey) == [chave(0xB2)])
    }

    @Test("Abrir a sessao com qualquer aparelho pareado: quem nao tem credencial aqui leva notPaired e nenhuma credencial sai")
    func abrirSemAparelhoEsperado() async throws {
        let credenciais = CredenciaisEmMemoria()
        try await credenciais.save(registro(0xA1))
        try await credenciais.save(registro(0xB2))
        await #expect(throws: ColdError.notPaired) {
            try await ColdDevice.credentialRejected(nil, allowPairing: false, credentials: credenciais)
        }
        #expect(try await credenciais.pairingRecords().map(\.deviceStaticPublicKey) == [chave(0xA1), chave(0xB2)])
    }

    @Test("Nenhuma credencial casou: com a do aparelho esperado guardada, respondeu outro (wrongDevice); sem ela, notPaired")
    func outroAparelhoOuSemConexao() throws {
        let guardados = [try registro(0xA1)]
        #expect(ColdDevice.unknownDeviceError(allowPairing: false, expectedDevice: chave(0xA1), records: guardados) == .wrongDevice)
        #expect(ColdDevice.unknownDeviceError(allowPairing: false, expectedDevice: chave(0xB2), records: guardados) == .notPaired)
        #expect(ColdDevice.unknownDeviceError(allowPairing: true, expectedDevice: chave(0xB2), records: guardados) == .wrongDevice)
    }

    @Test("Aparelho com carteira nunca sai por aqui, nem pedido pelo nome; sem aparelho, saem todos os sem carteira")
    func nuncaOComCarteira() async throws {
        let credenciais = CredenciaisEmMemoria()
        try await credenciais.save(registro(0xA1))
        try await credenciais.save(registro(0xB2))
        try await credenciais.save(registro(0xC3))
        #expect(try await ColdPairingRecovery.forgetOrphans(in: credenciais, walletDevices: [chave(0xA1)], device: chave(0xA1)).isEmpty)
        #expect(try await credenciais.pairingRecords().count == 3)
        #expect(try await ColdPairingRecovery.forgetOrphans(in: credenciais, walletDevices: [chave(0xA1)]) == [chave(0xB2), chave(0xC3)])
        #expect(try await credenciais.pairingRecords().map(\.deviceStaticPublicKey) == [chave(0xA1)])
    }
}
