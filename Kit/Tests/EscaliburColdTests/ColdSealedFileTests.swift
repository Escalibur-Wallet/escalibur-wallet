import Foundation
import Testing
@testable import EscaliburCold

extension ColdFileSeal {
    /// Um selo de teste: a marca na frente e os bytes trocados. Abre so o que ele mesmo selou, como a chave do indice no app.
    static let deTeste = ColdFileSeal.comMarca("SELO")

    static func comMarca(_ marca: String) -> ColdFileSeal {
        let prefixo = Data(marca.utf8)
        return ColdFileSeal(
            seal: { plain in prefixo + Data(plain.map { $0 ^ 0x5A }) },
            open: { blob in
                guard blob.starts(with: prefixo) else { throw CocoaError(.fileReadCorruptFile) }
                return Data(blob.dropFirst(prefixo.count).map { $0 ^ 0x5A })
            }
        )
    }
}

@Suite("Arquivos da fria cifrados no aparelho")
struct ColdSealedFileTests {
    private static func pasta() -> URL {
        let pasta = FileManager.default.temporaryDirectory.appendingPathComponent("fria-selo-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: pasta, withIntermediateDirectories: true)
        return pasta
    }

    private static func toque(_ carteira: UUID, _ quando: Date) -> ColdTapRecord {
        ColdTapRecord(walletID: carteira, startedAt: quando, duration: 1, purpose: .readAccounts, step: 1,
                      outcome: .completed, counters: ColdTapCounters())
    }

    @Test("Grava cifrado, sem o JSON nem os nomes dos campos no disco, e relido so com o mesmo selo")
    func gravaCifrado() throws {
        let pasta = Self.pasta()
        defer { try? FileManager.default.removeItem(at: pasta) }
        let arquivo = pasta.appendingPathComponent("lista.bin")
        let texto = Data(#"[{"walletID":"abc","chainID":"ethereum"}]"#.utf8)
        try ColdSealedFile.write(texto, to: arquivo, seal: .deTeste)
        let bruto = try Data(contentsOf: arquivo)
        #expect(bruto.range(of: Data("walletID".utf8)) == nil && bruto.first != UInt8(ascii: "["))
        #expect(ColdSealedFile.read(arquivo, seal: .deTeste) == .sealed(texto))
        // Outra chave (outra instalacao): ilegivel, e nao o arquivo antigo.
        #expect(ColdSealedFile.read(arquivo, seal: .comMarca("OUTRA")) == .unreadable)
        let valores = try arquivo.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(valores.isExcludedFromBackup == true)
        ColdSealedFile.erase(arquivo)
        #expect(ColdSealedFile.read(arquivo, seal: .deTeste) == .none)
    }

    @Test("O arquivo em claro de antes e reconhecido como antigo; lixo que nao e lista JSON e ilegivel")
    func arquivoAntigo() throws {
        let pasta = Self.pasta()
        defer { try? FileManager.default.removeItem(at: pasta) }
        let arquivo = pasta.appendingPathComponent("antigo.json")
        let antigo = Data(#"[{"a":1}]"#.utf8)
        try antigo.write(to: arquivo)
        #expect(ColdSealedFile.read(arquivo, seal: .deTeste) == .legacy(antigo))
        try Data(#"{"a":1}"#.utf8).write(to: arquivo)
        #expect(ColdSealedFile.read(arquivo, seal: .deTeste) == .unreadable)
        try Data([0x00, 0xFF, 0x10]).write(to: arquivo)
        #expect(ColdSealedFile.read(arquivo, seal: .deTeste) == .unreadable)
    }

    @Test("O registro de toques nunca vai para o disco: fechado nao anota nem espera; aberto, so na memoria; fechar zera")
    func registroSoNaMemoria() async throws {
        let pasta = Self.pasta()
        defer { try? FileManager.default.removeItem(at: pasta) }
        let agora = Date(timeIntervalSince1970: 1_800_000_000)
        let loja = ColdTapLogStore(now: { agora })
        // O toque que chega com a sessao fechada nao fica esperando o destravar.
        await #expect(throws: ColdTapLogStore.Locked.self) { try await loja.append(Self.toque(UUID(), agora)) }
        await loja.open()
        #expect(try await loja.records().isEmpty)
        try await loja.append(Self.toque(UUID(), agora))
        try await loja.append(Self.toque(UUID(), agora))
        #expect(try await loja.records().count == 2)
        // Nenhum arquivo nasceu na pasta temporaria do processo por causa do registro.
        #expect(try FileManager.default.contentsOfDirectory(atPath: pasta.path).isEmpty)
        await loja.close()
        await #expect(throws: ColdTapLogStore.Locked.self) { try await loja.records() }
        await loja.open()
        #expect(try await loja.records().isEmpty)
        // O Apagar tudo zera a memoria aberta.
        try await loja.append(Self.toque(UUID(), agora))
        await loja.removeEverything()
        #expect(try await loja.records().isEmpty)
    }
}

@Suite("Registro de toques: a ordem do travar e do destravar")
struct ColdTapLogEpochTests {
    @Test("Um destravar mais velho que chega depois de um travar mais novo nao reabre o registro")
    func ordem() async throws {
        let loja = ColdTapLogStore()
        await loja.close(epoch: 2)
        await loja.open(epoch: 1)
        await #expect(throws: ColdTapLogStore.Locked.self) { try await loja.records() }
        await loja.open(epoch: 3)
        #expect(try await loja.records().isEmpty)
    }
}

@Suite("Respostas do aparelho na leitura das contas")
struct ColdReadFailureTests {
    @Test("A licenca pendente, a tela de encostar que precisa abrir de novo e a recusa sao casos diferentes")
    func casos() {
        let licenca = ColdFailure(code: 4, message: "Escalibur: allow this phone on the device first")
        #expect(licenca.isPermissionPending && licenca.isActionCancelled && !licenca.isConnectScreenNeeded)
        let tela = ColdFailure(code: 3, message: "Escalibur: open the connect screen again")
        #expect(tela.isConnectScreenNeeded && !tela.isPermissionPending && !tela.isNoScreenDuringTap)
        let recusa = ColdFailure(code: 4, message: "Action cancelled by user")
        #expect(recusa.isActionCancelled && !recusa.isPermissionPending)
        #expect(!ColdFailure(code: 3, message: "Escalibur: the challenge is 32 bytes").isConnectScreenNeeded)
    }
}
