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

    @Test("Estado 0 com credencial local, ao buscar as contas: o pedido para em notPaired e a credencial FICA; parear segue")
    func estadoZeroNaoApaga() async throws {
        let credenciais = CredenciaisEmMemoria()
        let guardado = try registro(0xA1)
        try await credenciais.save(guardado)
        try await credenciais.save(registro(0xB2))
        // O aparelho responde estado 0 tambem num erro interno: ouvir isso nao apaga o pareamento (pentest final, 07/12/2026).
        #expect(throws: ColdError.notPaired) { try ColdDevice.credentialRejected(allowPairing: false) }
        #expect(try await credenciais.pairingRecords().map(\.deviceStaticPublicKey) == [chave(0xA1), chave(0xB2)])
        // No pareamento (Conectar de novo), o mesmo estado 0 nao e erro: o codigo segue, e a credencial de antes so sai
        // quando o registro novo e gravado por cima.
        try ColdDevice.credentialRejected(allowPairing: true)
        #expect(try await credenciais.pairingRecords().map(\.deviceStaticPublicKey) == [chave(0xA1), chave(0xB2)])
        let novo = ColdPairingRecord(deviceStaticPublicKey: chave(0xA1), hostStaticPrivateKey: guardado.hostStaticPrivateKey, credential: [0x99])
        try await credenciais.save(novo)
        let ficaram = try await credenciais.pairingRecords()
        #expect(ficaram.count == 2)
        #expect(ficaram.first { $0.deviceStaticPublicKey == chave(0xA1) }?.credential == [0x99])
    }

    @Test("A conversa com o aparelho nunca apaga credencial: o remove so existe nas acoes do dono")
    func soODonoApaga() throws {
        let pasta = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/EscaliburCold").standardizedFileURL
        var comRemove: [String] = []
        let arquivos = FileManager.default.enumerator(at: pasta, includingPropertiesForKeys: nil)
        while let arquivo = arquivos?.nextObject() as? URL {
            guard arquivo.pathExtension == "swift" else { continue }
            let texto = try String(contentsOf: arquivo, encoding: .utf8)
            let vivo = texto.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
            if vivo.contains("credentials.remove(") || vivo.contains("credentials .remove(") { comRemove.append(arquivo.lastPathComponent) }
        }
        #expect(comRemove == ["ColdPairingRecovery.swift"])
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
