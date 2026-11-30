import EscaliburChains
import EscaliburCore
@testable import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburCold

private func hex(_ s: String) -> [UInt8] { Hex.decode(s.replacingOccurrences(of: " ", with: ""))! }

/// O enquadramento do THP em APDUs, contra os vetores de `escalibur-cold/NFC-FORMATO.md` (secao 9). O mesmo codigo serve
/// ao Core NFC do app e a ponte UDP do emulador.
@Suite("Carteira fria: APDUs do NFC (vetores do NFC-FORMATO)")
struct ColdAPDUTests {
    @Test("9.1: SELECT do AID e a resposta (v1, 244 B, tela 01, toque 1)")
    func select() throws {
        #expect(ColdAPDU.select() == hex("00 A4 04 00 09 F0 45 53 43 43 4F 4C 44 01 00"))
        let info = try ColdAPDU.parseSelect(hex("01 F4 01 00 01 90 00"))
        #expect(info == ColdAPDU.SelectInfo(version: 1, packetSize: 244, screen: ColdAPDU.Screen.connect, tapCounter: 1))
        #expect(ColdAPDU.commandDataCount(ColdAPDU.select()) == 9)
    }

    @Test("9.2: a alocacao de canal num EXCHANGE, e a resposta remontada num quadro THP")
    func allocation() throws {
        let nonce: [UInt8] = [0, 1, 2, 3, 4, 5, 6, 7]
        let packet = try THPFrame(control: THPControl.channelAllocationRequest, channel: THPFrame.broadcastChannel, data: nonce)
            .packets(packetSize: ColdAPDU.packetSize)
        #expect(packet.count == 1 && packet[0].count == 244)
        #expect(ColdAPDU.trimmed(packet[0]) == hex("40 FF FF 00 0C 00 01 02 03 04 05 06 07 95 67 71 04"))
        let apdu = try ColdAPDU.exchange(packet[0])
        #expect(apdu == hex("80 E0 00 00 11 40 FF FF 00 0C 00 01 02 03 04 05 06 07 95 67 71 04 00"))
        #expect(apdu.count == 23 && ColdAPDU.commandDataCount(apdu) == 17)
        #expect(try ColdAPDU.parse(hex("90 00")).status == .ok)

        #expect(try ColdAPDU.exchange(nil) == hex("80 E0 00 00 00"))
        let reply = try ColdAPDU.parse(hex("41 FF FF 00 1C 00 01 02 03 04 05 06 07 12 34 0A 04 54 33 57 31 10 00 18 02 20 01 28 02 7E 97 6F 55 90 00"))
        #expect(reply.status == .ok && reply.data.count == 33)
        var reassembler = THPReassembler()
        guard case .frame(let frame) = reassembler.push(try ColdAPDU.padded(reply.data)) else {
            Issue.record("o pacote completado nao virou um quadro (CRC?)")
            return
        }
        #expect(frame.control == THPControl.channelAllocationResponse && frame.channel == THPFrame.broadcastChannel)
        #expect(Array(frame.data[0..<8]) == nonce)
        #expect(UInt16(frame.data[8]) << 8 | UInt16(frame.data[9]) == 0x1234)
        let properties = try ColdDeviceProperties(encoded: Array(frame.data[10...]))
        #expect(properties.internalModel == "T3W1" && properties.pairingMethods == [.codeEntry])
    }

    @Test("9.3 e a tabela de SW: cada palavra de estado no caso certo")
    func statusWords() throws {
        #expect(try ColdAPDU.parse(hex("69 85")).status == .notNow)
        #expect(try ColdAPDU.parse(hex("6A 82")).status == .notFound)
        #expect(try ColdAPDU.parse(hex("6A 80")).status == .malformed)
        #expect(try ColdAPDU.parse(hex("6A 84")).status == .retry)
        #expect(try ColdAPDU.parse(hex("91 03")).status == .more(3))
        #expect(try ColdAPDU.parse(hex("6F 00")).status == .internalError)
        #expect(try ColdAPDU.parse(hex("67 00")).status == .other(0x6700))
        #expect(throws: ColdNFCError.wrongDevice) { try ColdAPDU.parseSelect(hex("6A 82")) }
        #expect(throws: ColdNFCError.noResponse) { try ColdAPDU.parseSelect(hex("69 85")) }
        // Outra versao do formato, ou outro tamanho de pacote: nao e a conversa deste app.
        #expect(throws: ColdNFCError.wrongDevice) { try ColdAPDU.parseSelect(hex("02 F4 01 00 01 90 00")) }
        #expect(throws: ColdNFCError.wrongDevice) { try ColdAPDU.parseSelect(hex("01 40 01 00 01 90 00")) }
        #expect(throws: ColdNFCError.malformed) { try ColdAPDU.parse([0x90]) }
    }

    @Test("Enchimento: pacote todo zero vai como 1 byte 00 (Lc nunca e 0); cortar e completar e reversivel")
    func padding() throws {
        let zeros = [UInt8](repeating: 0, count: 244)
        #expect(try ColdAPDU.exchange(zeros) == hex("80 E0 00 00 01 00 00"))
        var packet = [UInt8](repeating: 0, count: 244)
        packet[0] = 0x20; packet[5] = 0x07; packet[100] = 0x00; packet[101] = 0x09
        #expect(try ColdAPDU.padded(ColdAPDU.trimmed(packet)) == packet)
        #expect(throws: ColdNFCError.malformed) { try ColdAPDU.exchange([UInt8](repeating: 1, count: 245)) }
        #expect(throws: ColdNFCError.malformed) { try ColdAPDU.padded([UInt8](repeating: 1, count: 245)) }
    }
}

/// Um cartao de mentira: aceita pacotes, devolve os da fila e simula fila cheia, campo que cai e outro AID.
actor CartaoFalso: ColdAPDUChannel {
    private(set) var comandos: [[UInt8]] = []
    private(set) var recebidos: [[UInt8]] = []
    private var fila: [[UInt8]] = []
    var cheiaVezes = 0
    var caiNoComando: Int?
    var respostaSelect = hex("01 F4 01 00 01 90 00")

    init(fila: [[UInt8]] = [], cheiaVezes: Int = 0, caiNoComando: Int? = nil, respostaSelect: [UInt8]? = nil) {
        self.fila = fila
        self.cheiaVezes = cheiaVezes
        self.caiNoComando = caiNoComando
        if let respostaSelect { self.respostaSelect = respostaSelect }
    }

    func poe(_ pacote: [UInt8]) { fila.append(pacote) }

    func transmit(_ command: [UInt8]) async throws -> [UInt8] {
        comandos.append(command)
        if comandos.count == caiNoComando { throw ColdNFCError.movedAway }
        if command.starts(with: [0x00, 0xA4]) { return respostaSelect }
        if command.count > 5 {
            if cheiaVezes > 0 {
                cheiaVezes -= 1
                return [0x6A, 0x84]
            }
            recebidos.append(Array(command[5..<(5 + Int(command[4]))]))
        }
        guard !fila.isEmpty else { return [0x90, 0x00] }
        let saida = ColdAPDU.trimmed(fila.removeFirst())
        return saida + (fila.isEmpty ? [0x90, 0x00] : [0x91, UInt8(min(fila.count, 0xFF))])
    }
}

/// O que o transporte avisou.
actor Avisos {
    private(set) var toques: [ColdTapSummary] = []
    private(set) var interrupcoes: [ColdNFCError] = []
    private(set) var etapas: [ColdTapStage] = []
    func toque(_ s: ColdTapSummary) { toques.append(s) }
    func interrupcao(_ e: ColdNFCError) { interrupcoes.append(e) }
    func etapa(_ e: ColdTapStage) { etapas.append(e) }
}

@Suite("Carteira fria: o THP por toques (transporte do NFC)")
struct ColdTapTransportTests {
    static func pacote(_ primeiro: UInt8, _ resto: [UInt8] = []) -> [UInt8] {
        let corpo = [primeiro] + resto
        return corpo + [UInt8](repeating: 0, count: 244 - corpo.count)
    }

    static func transporte(_ avisos: Avisos) -> ColdTapTransport {
        ColdTapTransport(pollInterval: .milliseconds(2), onTapEnded: { await avisos.toque($0) },
                         onInterrupted: { await avisos.interrupcao($0) })
    }

    @Test("Sem toque, receber espera so ate o prazo; com o toque, o pacote do aparelho volta completado com zeros")
    func receiveAcrossTaps() async throws {
        let avisos = Avisos()
        let t = Self.transporte(avisos)
        await #expect(throws: ColdTransportError.timeout) { _ = try await t.receive(timeout: .milliseconds(30)) }

        let cartao = CartaoFalso(fila: [Self.pacote(0x41, [0xFF, 0xFF, 0x00, 0x02, 0xAB])])
        let info = try await t.attach(cartao)
        #expect(info.screen == 1)
        let recebido = try await t.receive(timeout: .seconds(1))
        #expect(recebido == Self.pacote(0x41, [0xFF, 0xFF, 0x00, 0x02, 0xAB]))

        let fim = await t.endTap()
        #expect(fim?.outcome == .completed)
        // Contados como o aparelho conta: so os dados dos C-APDU e dos R-APDU (NFC-FORMATO 6).
        #expect(fim?.counters.apdus == 2)
        #expect(fim?.counters.apduBytesToDevice == 9)
        #expect(fim?.counters.apduBytesFromDevice == 5 + 6)
        #expect(await t.tapActive == false)
        #expect(await avisos.toques.count == 1)
    }

    @Test("Mandar sem toque espera o proximo; o cartao recebe o pacote sem os zeros do fim")
    func sendWaitsForTap() async throws {
        let t = Self.transporte(Avisos())
        let cartao = CartaoFalso()
        let envio = Task { try await t.send(Self.pacote(0x20, [0x12, 0x34])) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await cartao.comandos.isEmpty)
        try await t.attach(cartao)
        try await envio.value
        #expect(await cartao.recebidos == [[0x20, 0x12, 0x34]])
    }

    @Test("6A 84 (fila cheia no aparelho): repete o mesmo APDU, e o pacote entra uma vez so")
    func queueFull() async throws {
        let t = Self.transporte(Avisos())
        let cartao = CartaoFalso(cheiaVezes: 2)
        try await t.attach(cartao)
        try await t.send(Self.pacote(0x04, [0x01]))
        let comandos = await cartao.comandos
        #expect(comandos.count == 4)  // SELECT e tres vezes o mesmo EXCHANGE
        #expect(comandos[1] == comandos[2] && comandos[2] == comandos[3])
        #expect(await cartao.recebidos == [[0x04, 0x01]])
    }

    @Test("O iPhone saiu no meio: o toque vai para o registro, a tela fica sabendo, e o pacote segue no toque seguinte")
    func movedAwayResumes() async throws {
        let avisos = Avisos()
        let t = Self.transporte(avisos)
        try await t.attach(CartaoFalso(caiNoComando: 2))
        let envio = Task { try await t.send(Self.pacote(0x04, [0x09])) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await avisos.interrupcoes == [.movedAway])
        #expect(await avisos.toques.map(\.outcome) == [.movedAway])
        let segundo = CartaoFalso()
        try await t.attach(segundo)
        try await envio.value
        #expect(await segundo.recebidos == [[0x04, 0x09]])
    }

    @Test("Outro cartao (6A 82 no SELECT): aparelho errado, e o toque fica no registro")
    func wrongCard() async throws {
        let avisos = Avisos()
        let t = Self.transporte(avisos)
        await #expect(throws: ColdNFCError.wrongDevice) { try await t.attach(CartaoFalso(respostaSelect: hex("6A 82"))) }
        #expect(await avisos.toques.map(\.outcome) == [.wrongDevice])
        #expect(await t.tapActive == false)
    }

    @Test("Esperar um toque sai com o cancelamento da tarefa (o X na tela do app)")
    func cancelWhileWaiting() async throws {
        let t = Self.transporte(Avisos())
        let envio = Task { try await t.send(Self.pacote(0x04)) }
        try await Task.sleep(for: .milliseconds(20))
        envio.cancel()
        await #expect(throws: CancellationError.self) { try await envio.value }
    }

    @Test("Pareamento no NFC: o pedido chegou e o aparelho espera o dono; o toque acaba e a tela pede a confirmacao")
    func flowEndsTapWhenDeviceWaits() async throws {
        let avisos = Avisos()
        let flow = ColdTapFlow(purpose: .pairing, pollInterval: .milliseconds(2)) { await avisos.etapa($0) }
        try await flow.transport.attach(CartaoFalso())
        await flow.deviceWillWaitForUser(.approvePairing)
        #expect(await flow.transport.tapActive == false)
        #expect(await avisos.etapas == [.confirmOnDevice(step: 2, screen: "pairing")])  // o proximo toque e o 2
        #expect(await flow.currentStep() == 2)
        let registros = await flow.records()
        #expect(registros.count == 1 && registros[0].step == 1 && registros[0].purpose == .pairing && registros[0].passedAllChecks)
    }
}

@Suite("Carteira fria: registro de toques")
struct ColdTapLogTests {
    static func contas(_ doAparelho: [(String, Int)]) -> ColdTapCounters {
        var c = ColdTapCounters()
        c.apdus = 3
        c.messagesToDevice = [ColdTapMessage(name: "thpPairingRequest", bytes: 30)]
        c.messagesFromDevice = doAparelho.map { ColdTapMessage(name: $0.0, bytes: $0.1) }
        return c
    }

    @Test("Conferencias: so o que o pedido espera, e de tamanho razoavel")
    func audit() {
        let certo = ColdTapRecord(walletID: nil, startedAt: Date(), duration: 1, purpose: .pairing, step: 2, outcome: .completed,
                                  counters: Self.contas([("thpPairingRequestApproved", 0), ("thpCodeEntryCommitment", 34)]))
        #expect(certo.passedAllChecks)
        // Uma chave publica no meio do pareamento nao e daquele pedido.
        let estranho = ColdTapRecord(walletID: nil, startedAt: Date(), duration: 1, purpose: .pairing, step: 2, outcome: .completed,
                                     counters: Self.contas([("publicKey", 120)]))
        #expect(estranho.checks.first { $0.kind == .onlyExpectedMessages }?.passed == false)
        #expect(estranho.checks.first { $0.kind == .onlyExpectedMessages }?.detail == ["publicKey"])
        let grande = ColdTapRecord(walletID: nil, startedAt: Date(), duration: 1, purpose: .readAccounts, step: 1, outcome: .completed,
                                   counters: Self.contas([("ethereumPublicKey", 5000)]))
        #expect(grande.checks.first { $0.kind == .sizesWithinBounds }?.passed == false)
        #expect(grande.checks.first { $0.kind == .onlyExpectedMessages }?.passed == true)
    }

    @Test("So na memoria da sessao: filtra por carteira, apaga a esquecida, tira o que passou de 90 dias e some ao fechar")
    func store() async throws {
        let agora = Date(timeIntervalSince1970: 1_800_000_000)
        let carteira = UUID(), outra = UUID()
        let loja = ColdTapLogStore(now: { agora })
        func registro(_ id: UUID?, diasAtras: Double) -> ColdTapRecord {
            ColdTapRecord(walletID: id, startedAt: agora.addingTimeInterval(-diasAtras * 86_400), duration: 0.8, purpose: .readAccounts,
                          step: 1, outcome: .completed, counters: Self.contas([("publicKey", 150)]))
        }
        // Fechado (app travado): nada e lido nem anotado, e nada espera o proximo destravar.
        await #expect(throws: ColdTapLogStore.Locked.self) { try await loja.append(registro(carteira, diasAtras: 0)) }
        await loja.open()
        #expect(try await loja.records().isEmpty)
        try await loja.append(registro(carteira, diasAtras: 1))
        try await loja.append(contentsOf: [registro(carteira, diasAtras: 2), registro(outra, diasAtras: 3), registro(carteira, diasAtras: 91)])
        #expect(try await loja.records(walletID: carteira).count == 2)
        #expect(try await loja.records().count == 3)
        #expect(try await loja.records(walletID: carteira).first?.startedAt == agora.addingTimeInterval(-86_400))

        try await loja.removeAll(walletID: carteira)
        #expect(try await loja.records().map(\.walletID) == [outra])

        // Travou: a sessao acabou e o registro some inteiro; o proximo destravar abre vazio.
        await loja.close()
        #expect(await loja.isOpen == false)
        await #expect(throws: ColdTapLogStore.Locked.self) { _ = try await loja.records() }
        await loja.open()
        #expect(try await loja.records().isEmpty)

        // Um travar mais novo que chegou antes nao e desfeito por um destravar mais velho.
        await loja.close(epoch: 5)
        await loja.open(epoch: 4)
        #expect(await loja.isOpen == false)
    }
}

@Suite("Carteira fria: contas a partir das chaves publicas do aparelho")
struct ColdAccountsTests {
    @Test("Bitcoin e EVM iguais aos da carteira quente da mesma frase, sem chave privada")
    func accounts() throws {
        let frase = Array(repeating: "all", count: 12).joined(separator: " ")
        let seed = try BIP39.seed(phrase: BIP39.canonical(frase))
        defer { seed.wipe() }
        let master = try HDKey.master(seed: seed, curve: .secp256k1)
        defer { master.wipe() }
        let h = DerivationPath.hardened
        let btcNode = try master.derive(DerivationPath(components: [h(84), h(0), h(0)]))
        let evmNode = try master.derive(DerivationPath(components: [h(44), h(60), h(0), 0]))
        let btc = ColdPublicKey(depth: 3, fingerprint: 0, childNumber: h(0), chainCode: btcNode.chainCode.withUnsafeBytes { Array($0) },
                                publicKey: try btcNode.publicKey(), xpub: "", rootFingerprint: 0x73C5DA0A)
        let evm = ColdPublicKey(depth: 4, fingerprint: 0, childNumber: 0, chainCode: evmNode.chainCode.withUnsafeBytes { Array($0) },
                                publicKey: try evmNode.publicKey(), xpub: "", rootFingerprint: nil)
        let contas = try ColdDevice.accounts(bitcoin: btc, evm: evm)
        // As duas chaves estendidas dao Bitcoin e as EVM; as outras redes vem cada uma da sua mensagem (otherAccount).
        let duas = ColdDevice.readableChains.filter { $0.id == "bitcoin" || $0.family == .evm }
        let quentes = try AccountDeriver.deriveUnchecked(WalletSecret.from(phrase: BIP39.canonical(frase), language: .english),
                                                 chains: duas).accounts
        #expect(contas.count == duas.count)
        #expect(contas == quentes)
        #expect(contas.first { $0.chainID == "bitcoin" }?.address == "bc1qannfxke2tfd4l7vhepehpvt05y83v3qsf6nfkk")
        // Uma chave fora do caminho (profundidade errada) e recusada.
        let torta = ColdPublicKey(depth: 2, fingerprint: 0, childNumber: h(0), chainCode: btc.chainCode, publicKey: btc.publicKey, xpub: "",
                                  rootFingerprint: nil)
        #expect(throws: ColdError.self) { try ColdDevice.accounts(bitcoin: torta, evm: evm) }
    }
}
