import EscaliburChains
import EscaliburCold
import EscaliburCore
@testable import EscaliburKeys
import Foundation
import Testing

/// A prova contra o EMULADOR da Escalibur Cold (nunca um aparelho): canal, handshake, pareamento por codigo,
/// credencial de reconexao, sessao sem passphrase do host, e os enderecos que o aparelho deriva iguais aos que
/// o nucleo da carteira quente deriva para a mesma frase de teste publica ("all" x 12).
///
/// Pulado quando o emulador nao esta nesta maquina (CI): ver `EmuladorCold.disponivel`. Porta padrao 21500
/// (ESCALIBUR_COLD_PORTA muda); o auxiliar usa da porta ate porta + 6.
@Suite("Carteira fria: contra o emulador", .serialized)
struct ColdEmulatorTests {
    static let frase = Array(repeating: "all", count: 12).joined(separator: " ")
    static let app = ColdHostIdentity(hostName: "Teste do Kit", appName: "Escalibur Wallet")

    /// O que a carteira quente deriva para a frase de teste, pelo mesmo caminho padrao do app.
    static func carteiraQuente(_ chain: Chain, account: UInt32 = 0) throws -> (address: String, accountKey: HDKey) {
        let seed = try BIP39.seed(phrase: BIP39.canonical(frase))
        defer { seed.wipe() }
        let master = try HDKey.master(seed: seed, curve: chain.family.curve)
        defer { master.wipe() }
        let key = try master.derive(DefaultPaths.path(for: chain, account: account))
        defer { key.wipe() }
        let h = DerivationPath.hardened
        let contaPath = chain.family == .evm ? [h(44), h(60), h(0), 0] : [h(84), h(0), h(account)]
        return (try Address.from(publicKey: key.publicKey(), chain: chain), try master.derive(DerivationPath(components: contaPath)))
    }

    @Test("Parear por codigo, abrir sessao e ler os enderecos BTC e EVM iguais aos da carteira quente; reconectar pela credencial",
          .enabled(if: EmuladorCold.disponivel, "emulador da Escalibur Cold nao encontrado nesta maquina"),
          .timeLimit(.minutes(5)))
    func fluxoCompleto() async throws {
        let emulador = try ProcessoEmulador(porta: EmuladorCold.porta)
        defer { emulador.encerra() }
        try await emulador.esperaPronto()

        let credenciais = CredenciaisEmMemoria()
        let diario = InteracaoEmulador.Diario()
        let interacao = InteracaoEmulador(emulador: emulador, diario: diario)

        // 1. Primeira conexao: o aparelho nao conhece o app, pareamento por codigo.
        let transporte = try TransporteUDP(porta: EmuladorCold.porta)
        let aparelho = ColdDevice(transport: transporte, credentials: credenciais, host: Self.app, interaction: interacao)
        let conexao = try await aparelho.connect()
        print("canal \(String(format: "%04x", conexao.channel)), \(conexao.properties.internalModel), protocolo \(conexao.properties.protocolVersion)")
        #expect(!conexao.reconnected)
        #expect(conexao.properties.internalModel == "T3W1")
        #expect(conexao.properties.pairingMethods.contains(.codeEntry))
        #expect(try await credenciais.pairingRecords().count == 1)
        #expect(await diario.telas.contains { $0.name == "thp_pairing_request" })

        // 2. Identidade.
        let f = try await aparelho.features()
        print("features: \(f.vendor ?? "-") \(f.version) modelo \(f.model ?? "-")/\(f.internalModel ?? "-") rotulo \(f.label ?? "-")")
        #expect(f.vendor == "escaliburwallet.com")
        #expect(f.internalModel == "T3W1" && f.initialized)
        #expect(f.passphraseAlwaysOnDevice == true)

        // 3. Sessao sem passphrase do host (a protecao esta desligada no emulador: carteira padrao).
        let sessao = try await aparelho.openSession()

        // 4. Bitcoin BIP-84 e EVM: o aparelho e a carteira quente dao o mesmo endereco.
        let btcQuente = try Self.carteiraQuente(.bitcoin)
        let evmQuente = try Self.carteiraQuente(.ethereum)
        let btc = try await aparelho.address(.bitcoin, showOnDevice: false, in: sessao)
        let evm = try await aparelho.address(.ethereum, showOnDevice: false, in: sessao)
        print("BTC aparelho \(btc) | quente \(btcQuente.address)")
        print("EVM aparelho \(evm) | quente \(evmQuente.address)")
        #expect(btc == btcQuente.address)
        #expect(btc == "bc1qannfxke2tfd4l7vhepehpvt05y83v3qsf6nfkk")
        #expect(evm == evmQuente.address)

        // 5. Os mesmos, conferidos na tela do aparelho (o auxiliar confirma).
        let antes = await diario.telas.count
        #expect(try await aparelho.address(.bitcoin, showOnDevice: true, in: sessao) == btcQuente.address)
        #expect(try await aparelho.address(.ethereum, showOnDevice: true, in: sessao) == evmQuente.address)
        #expect(await diario.telas.count > antes)

        // 6. Chaves publicas das contas iguais as da carteira quente.
        let xpubBTC = try await aparelho.accountPublicKey(.bitcoin, in: sessao)
        #expect(xpubBTC.publicKey == (try btcQuente.accountKey.publicKey()))
        #expect(xpubBTC.chainCode == btcQuente.accountKey.chainCode.withUnsafeBytes { Array($0) })
        let xpubEVM = try await aparelho.accountPublicKey(.ethereum, in: sessao)
        #expect(xpubEVM.publicKey == (try evmQuente.accountKey.publicKey()))
        #expect(xpubEVM.chainCode == evmQuente.accountKey.chainCode.withUnsafeBytes { Array($0) })
        print("xpub BTC \(xpubBTC.xpub)")

        // 7. Reconexao pela credencial com o canal antigo ainda vivo no aparelho: canal novo, sem codigo, e o
        //    aparelho substitui o canal sem pedir confirmacao (STATE_PAIRED_AUTOCONNECT).
        await aparelho.disconnect()
        let segundo = ColdDevice(transport: try TransporteUDP(porta: EmuladorCold.porta), credentials: credenciais,
                                 host: Self.app, interaction: interacao)
        let substituicao = try await segundo.connect()
        #expect(substituicao.reconnected && substituicao.confirmedWithoutUser)
        #expect(substituicao.deviceStaticPublicKey == conexao.deviceStaticPublicKey)
        let sessao2 = try await segundo.openSession()
        #expect(try await segundo.address(.bitcoin, showOnDevice: false, in: sessao2) == btcQuente.address)

        // 8. Aparelho desligado e ligado (os canais somem, o armazenamento fica): a credencial ainda vale, sem
        //    codigo, e o aparelho pede "Conectar?" na tela. Desde que o firmware exige PIN para parear (24/11/2026), o
        //    emulador de teste tem PIN e liga na tela do PIN, sem UDP nem debuglink antes dela: o auxiliar nao consegue
        //    destravar, e o passo fica como pendencia conhecida ate o auxiliar ter como digitar o PIN no boot.
        //    Rodar o passo deixaria o emulador parado na tela do PIN e derrubaria o passo 9: fica registrado e nao roda.
        withKnownIssue("passo 8 (desligar e ligar) nao roda com o emulador de PIN") {
            Issue.record("o emulador com PIN nao responde depois de reiniciar ate digitarem o PIN na tela")
        }

        // 9. Codigo errado: o aparelho recusa e nada e gravado.
        let outrasCredenciais = CredenciaisEmMemoria()
        let errado = ColdDevice(transport: try TransporteUDP(porta: EmuladorCold.porta), credentials: outrasCredenciais,
                                host: ColdHostIdentity(hostName: "Outro", appName: "Intruso"),
                                interaction: InteracaoEmulador(emulador: emulador, diario: diario, errarCodigo: true))
        await #expect(throws: ColdError.pairingCodeMismatch) { try await errado.connect() }
        #expect(try await outrasCredenciais.pairingRecords().isEmpty)

        _ = try await emulador.comando("eco")  // espera as confirmacoes que ainda estao na fila
        let erros = await diario.erros
        #expect(erros.isEmpty, "o auxiliar nao conseguiu confirmar: \(erros)")
        print("telas confirmadas: \(await diario.telas.map { $0.name ?? "?" })")
    }
}
