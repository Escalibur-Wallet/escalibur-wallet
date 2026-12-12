import EscaliburCore
import Foundation
import Testing
@testable import EscaliburCold

/// O chaveiro em memoria, com falhas a pedido.
private final class ItensEmMemoria: ColdCredentialItems, @unchecked Sendable {
    struct Falhou: Error {}
    private let trava = NSLock()
    private var itens: [String: Data] = [:]
    /// As chamadas, na ordem ("add nome", "update nome", "delete nome").
    private(set) var chamadas: [String] = []
    var falhaNoAdd = false
    var falhaNoUpdate = false
    var falhaNoDelete = false
    /// A leitura devolve outro conteudo (o item gravado nao volta igual).
    var leituraTrocada = false

    var nomes: [String] { trava.withLock { itens.keys.sorted() } }
    func conteudo(_ nome: String) -> Data? { trava.withLock { itens[nome] } }
    func por(_ dado: Data, nome: String) { trava.withLock { itens[nome] = dado } }

    func names(prefix: String) throws -> [String] { trava.withLock { itens.keys.filter { $0.hasPrefix(prefix) }.sorted() } }
    func read(_ name: String) throws -> Data? {
        trava.withLock { leituraTrocada && name.hasPrefix(ColdSealedCredentials.prefix) ? itens[name].map { _ in Data([0]) } : itens[name] }
    }
    func add(_ data: Data, name: String) throws {
        try trava.withLock {
            chamadas.append("add \(name)")
            guard !falhaNoAdd, itens[name] == nil else { throw Falhou() }
            itens[name] = data
        }
    }
    func update(_ data: Data, name: String) throws {
        try trava.withLock {
            chamadas.append("update \(name)")
            guard !falhaNoUpdate, itens[name] != nil else { throw Falhou() }
            itens[name] = data
        }
    }
    func delete(_ name: String) throws {
        try trava.withLock {
            chamadas.append("delete \(name)")
            guard !falhaNoDelete else { throw Falhou() }
            itens[name] = nil
        }
    }
}

/// Um selo de teste: o conteudo vira `marca || invertido`, e o nome depende da marca (a "chave").
private func selo(_ marca: UInt8) -> ColdCredentialSeal {
    ColdCredentialSeal(
        content: ColdFileSeal(seal: { Data([marca]) + Data($0.reversed()) },
                              open: { dado in
                                  guard dado.first == marca else { throw ItensEmMemoria.Falhou() }
                                  return Data(dado.dropFirst().reversed())
                              }),
        name: { aparelho in Hex.encode(ColdCrypto.sha256([marca] + aparelho).prefix(16).map { $0 }) })
}

private func chave(_ byte: UInt8) -> [UInt8] { [UInt8](repeating: byte, count: 32) }

private func registro(_ byte: UInt8, credencial: [UInt8]? = nil) -> ColdPairingRecord {
    let segredo = SecureBytes(capacity: 32)
    segredo.replaceAll(with: [UInt8](repeating: byte ^ 0xFF, count: 32))
    return ColdPairingRecord(deviceStaticPublicKey: chave(byte), hostStaticPrivateKey: segredo, credential: credencial ?? [byte, 0xC0])
}

/// O item da versao anterior: JSON em claro, com a chave do aparelho no nome.
private func antigo(_ byte: UInt8) -> (nome: String, dado: Data) {
    let hex = Hex.encode(chave(byte))
    let json = #"{"device":"\#(hex)","host":"\#(Hex.encode([UInt8](repeating: byte ^ 0xFF, count: 32)))","credential":"\#(Hex.encode([byte, 0xC0]))"}"#
    return ("cold." + hex, Data(json.utf8))
}

private func segredo(_ r: ColdPairingRecord) -> [UInt8] { r.hostStaticPrivateKey.withUnsafeBytes { Array($0) } }

@Suite("Carteira fria: credenciais de reconexao cifradas no chaveiro")
struct ColdSealedCredentialsTests {
    @Test("O item gravado e cifrado, e o nome nao traz 'cold.' nem a chave do aparelho")
    func gravaCifradoComNomeOpaco() async throws {
        let itens = ItensEmMemoria()
        let loja = ColdSealedCredentials(items: itens, seal: { selo(7) })
        let r = registro(0xA1)
        try await loja.save(r)
        let nomes = itens.nomes
        #expect(nomes.count == 1)
        let nome = try #require(nomes.first)
        #expect(nome.hasPrefix(ColdSealedCredentials.prefix))
        #expect(!nome.contains("cold"))
        #expect(!nome.contains(Hex.encode(chave(0xA1))))
        let gravado = try #require(itens.conteudo(nome))
        let texto = String(decoding: gravado, as: UTF8.self)
        #expect(!texto.contains(Hex.encode(chave(0xA1))))
        #expect(!texto.contains(Hex.encode(segredo(r))))
        let lidos = try await loja.pairingRecords()
        #expect(lidos.count == 1)
        #expect(lidos[0].deviceStaticPublicKey == chave(0xA1))
        #expect(segredo(lidos[0]) == segredo(r))
        #expect(lidos[0].credential == r.credential)
    }

    @Test("Travado (sem selo): nada e lido, gravado, apagado nem migrado")
    func travado() async throws {
        let itens = ItensEmMemoria()
        let velho = antigo(0xA1)
        itens.por(velho.dado, nome: velho.nome)
        let loja = ColdSealedCredentials(items: itens, seal: { nil })
        await #expect(throws: ColdCredentialsLocked()) { _ = try await loja.pairingRecords() }
        await #expect(throws: ColdCredentialsLocked()) { try await loja.save(registro(0xB2)) }
        await #expect(throws: ColdCredentialsLocked()) { try await loja.remove(deviceStaticPublicKey: chave(0xA1)) }
        await #expect(throws: ColdCredentialsLocked()) { _ = try await loja.migrateLegacy() }
        #expect(itens.nomes == [velho.nome])
        #expect(itens.chamadas.isEmpty)
    }

    @Test("Gravar de novo o mesmo aparelho altera no lugar: nunca apaga antes de gravar")
    func gravaNoLugar() async throws {
        let itens = ItensEmMemoria()
        let loja = ColdSealedCredentials(items: itens, seal: { selo(7) })
        try await loja.save(registro(0xA1))
        let nome = try #require(itens.nomes.first)
        try await loja.save(registro(0xA1, credencial: [0x99]))
        #expect(itens.chamadas.filter { !$0.hasPrefix("delete cold.") } == ["add \(nome)", "update \(nome)"])
        #expect(try await loja.pairingRecords().map(\.credential) == [[0x99]])

        // A gravacao que falha deixa a credencial de antes inteira.
        itens.falhaNoUpdate = true
        await #expect(throws: ItensEmMemoria.Falhou.self) { try await loja.save(registro(0xA1, credencial: [0x77])) }
        itens.falhaNoUpdate = false
        #expect(try await loja.pairingRecords().map(\.credential) == [[0x99]])
    }

    @Test("Migracao: o item em claro vira cifrado, lido de volta e conferido, e so entao o antigo sai")
    func migra() async throws {
        let itens = ItensEmMemoria()
        let a = antigo(0xA1), b = antigo(0xB2)
        itens.por(a.dado, nome: a.nome)
        itens.por(b.dado, nome: b.nome)
        let loja = ColdSealedCredentials(items: itens, seal: { selo(7) })
        // Antes de migrar, os antigos ja valem.
        #expect(try await loja.pairingRecords().map(\.deviceStaticPublicKey) == [chave(0xA1), chave(0xB2)])
        #expect(try await loja.migrateLegacy() == .init(moved: 2, left: 0))
        #expect(itens.nomes.allSatisfy { $0.hasPrefix(ColdSealedCredentials.prefix) })
        #expect(itens.nomes.count == 2)
        let lidos = try await loja.pairingRecords()
        #expect(Set(lidos.map(\.deviceStaticPublicKey)) == [chave(0xA1), chave(0xB2)])
        let la = try #require(lidos.first { $0.deviceStaticPublicKey == chave(0xA1) })
        #expect(segredo(la) == [UInt8](repeating: 0xA1 ^ 0xFF, count: 32))
        #expect(la.credential == [0xA1, 0xC0])
        // Cada antigo saiu depois do add do novo.
        for velho in [a.nome, b.nome] {
            let apagou = try #require(itens.chamadas.firstIndex(of: "delete \(velho)"))
            #expect(itens.chamadas[..<apagou].contains { $0.hasPrefix("add \(ColdSealedCredentials.prefix)") })
        }
        // De novo: nada a fazer.
        #expect(try await loja.migrateLegacy() == .init(moved: 0, left: 0))
    }

    @Test("Migracao que falha em qualquer ponto nao perde nada: o antigo fica e continua valendo; a seguinte termina")
    func migracaoInterrompida() async throws {
        let a = antigo(0xA1)
        // 1. O add do novo falha.
        var itens = ItensEmMemoria()
        itens.por(a.dado, nome: a.nome)
        var loja = ColdSealedCredentials(items: itens, seal: { selo(7) })
        itens.falhaNoAdd = true
        #expect(try await loja.migrateLegacy() == .init(moved: 0, left: 1))
        #expect(itens.nomes == [a.nome])
        #expect(try await loja.pairingRecords().map(\.deviceStaticPublicKey) == [chave(0xA1)])
        itens.falhaNoAdd = false
        #expect(try await loja.migrateLegacy() == .init(moved: 1, left: 0))
        #expect(try await loja.pairingRecords().count == 1)

        // 2. O novo nao volta igual na leitura: o antigo nao sai.
        itens = ItensEmMemoria()
        itens.por(a.dado, nome: a.nome)
        loja = ColdSealedCredentials(items: itens, seal: { selo(7) })
        itens.leituraTrocada = true
        #expect(try await loja.migrateLegacy() == .init(moved: 0, left: 1))
        #expect(itens.nomes.contains(a.nome))
        #expect(!itens.chamadas.contains("delete \(a.nome)"))
        itens.leituraTrocada = false
        #expect(try await loja.migrateLegacy() == .init(moved: 1, left: 0))
        #expect(itens.nomes.count == 1)
        #expect(try await loja.pairingRecords().map(\.deviceStaticPublicKey) == [chave(0xA1)])

        // 3. O apagar do antigo falha: os dois ficam, a leitura devolve um so, e a seguinte so apaga.
        itens = ItensEmMemoria()
        itens.por(a.dado, nome: a.nome)
        loja = ColdSealedCredentials(items: itens, seal: { selo(7) })
        itens.falhaNoDelete = true
        #expect(try await loja.migrateLegacy() == .init(moved: 0, left: 1))
        #expect(itens.nomes.count == 2)
        #expect(try await loja.pairingRecords().count == 1)
        itens.falhaNoDelete = false
        #expect(try await loja.migrateLegacy() == .init(moved: 1, left: 0))
        #expect(itens.nomes.count == 1)
    }

    @Test("Migracao nao troca um pareamento novo pelo antigo; lixo em 'cold.' fica onde esta")
    func migracaoNaoSobrescreve() async throws {
        let itens = ItensEmMemoria()
        let loja = ColdSealedCredentials(items: itens, seal: { selo(7) })
        try await loja.save(registro(0xA1, credencial: [0x99]))
        let a = antigo(0xA1)
        itens.por(a.dado, nome: a.nome)
        itens.por(Data("nao e json".utf8), nome: "cold.lixo")
        // O antigo de outro aparelho guardado com o nome errado nao vale.
        itens.por(antigo(0xB2).dado, nome: "cold." + Hex.encode(chave(0xC3)))
        #expect(try await loja.pairingRecords().map(\.credential) == [[0x99]])
        #expect(try await loja.migrateLegacy() == .init(moved: 1, left: 2))
        #expect(try await loja.pairingRecords().map(\.credential) == [[0x99]])
        #expect(itens.nomes.filter { $0.hasPrefix("cold.") }.count == 2)
    }

    @Test("Esquecer apaga o item cifrado e o antigo daquele aparelho, e so eles")
    func esquecer() async throws {
        let itens = ItensEmMemoria()
        let loja = ColdSealedCredentials(items: itens, seal: { selo(7) })
        try await loja.save(registro(0xA1))
        let b = antigo(0xB2), c = antigo(0xC3)
        itens.por(b.dado, nome: b.nome)
        itens.por(c.dado, nome: c.nome)
        try await loja.remove(deviceStaticPublicKey: chave(0xB2))
        #expect(try await loja.pairingRecords().map(\.deviceStaticPublicKey) == [chave(0xA1), chave(0xC3)])
        try await loja.remove(deviceStaticPublicKey: chave(0xA1))
        #expect(try await loja.pairingRecords().map(\.deviceStaticPublicKey) == [chave(0xC3)])
        #expect(try await ColdPairingRecovery.forgetOrphans(in: loja, walletDevices: []) == [chave(0xC3)])
        #expect(itens.nomes.isEmpty)
    }

    @Test("Troca da chave do selo: cada item passa para a chave nova conferido, e so entao o de antes sai; a falha nao perde nada")
    func trocaDeChave() async throws {
        let itens = ItensEmMemoria()
        let antes = ColdSealedCredentials(items: itens, seal: { selo(7) })
        try await antes.save(registro(0xA1))
        try await antes.save(registro(0xB2))
        let depois = ColdSealedCredentials(items: itens, seal: { selo(8) })
        #expect(try await depois.pairingRecords().isEmpty)

        // O add do item novo falha: nada sai.
        itens.falhaNoAdd = true
        #expect(throws: ItensEmMemoria.Falhou.self) { try depois.reseal(from: selo(7)) }
        itens.falhaNoAdd = false
        #expect(try await antes.pairingRecords().count == 2)

        // O apagar do antigo falha depois do primeiro passar: os dois selos ainda leem o que e deles, e a seguinte termina.
        itens.falhaNoDelete = true
        #expect(throws: ItensEmMemoria.Falhou.self) { try depois.reseal(from: selo(7)) }
        itens.falhaNoDelete = false
        #expect(try await antes.pairingRecords().count == 2)
        #expect(try depois.reseal(from: selo(7)) == 2)
        #expect(try await antes.pairingRecords().isEmpty)
        let lidos = try await depois.pairingRecords()
        #expect(Set(lidos.map(\.deviceStaticPublicKey)) == [chave(0xA1), chave(0xB2)])
        #expect(segredo(try #require(lidos.first { $0.deviceStaticPublicKey == chave(0xA1) })) == segredo(registro(0xA1)))
        #expect(itens.nomes.count == 2)
        #expect(try depois.reseal(from: selo(7)) == 0)
    }

    @Test("Item cifrado por outra chave nao abre, nao conta e nao e apagado; item movido para outro nome nao vale")
    func outraChave() async throws {
        let itens = ItensEmMemoria()
        try await ColdSealedCredentials(items: itens, seal: { selo(7) }).save(registro(0xA1))
        let outra = ColdSealedCredentials(items: itens, seal: { selo(8) })
        #expect(try await outra.pairingRecords().isEmpty)
        #expect(itens.nomes.count == 1)
        // O conteudo de um aparelho copiado para o nome de outro.
        let loja = ColdSealedCredentials(items: itens, seal: { selo(7) })
        let nome = try #require(itens.nomes.first)
        itens.por(try #require(itens.conteudo(nome)), nome: ColdSealedCredentials.prefix + selo(7).name(chave(0xB2)))
        #expect(try await loja.pairingRecords().map(\.deviceStaticPublicKey) == [chave(0xA1)])
    }
}
