import EscaliburCore
import Foundation
import Testing
@testable import EscaliburCold

/// A Escalibur Cold de mentira do outro lado do NFC para a foto: o cartao (fila, SELECT, EXCHANGE), o THP de um canal ja
/// cifrado como o `trezor-thp` do firmware (`rust/trezor-thp/src/channel/mod.rs`: ACK so depois de remontar e conferir o CRC,
/// inicio com o bit repetido leva o ACK de novo, inicio novo com a resposta ainda sem ACK e ignorado, continuacao que
/// sobra estraga o CRC e a mensagem e descartada, a resposta sem ACK sai de novo com o campo presente) e o
/// `imagem_entregar.py` (a foto fica no aparelho entre os canais; so a parte do `recebidos` entra).
actor CartaoDaFoto: ColdAPDUChannel {
    /// Como o APDU numero N (contando so os EXCHANGE) se perde.
    enum Queda: Sendable {
        /// O C-APDU nao chega ao cartao (nada aceito).
        case antes
        /// O cartao aceitou e respondeu, e a resposta se perdeu (o que saiu da fila do cartao some).
        case depois
    }

    private(set) var canal: UInt16
    private var cifra: NoiseTransport
    /// false: o canal morreu no aparelho (a tela de encostar fechou e abriu); o pacote dele leva UNALLOCATED_CHANNEL.
    private var vivo = true
    private var esperaDoHost = false
    private var meuSeq = false
    private var montador = THPReassembler()
    private var recebendo = false
    /// A resposta que ainda espera o ACK do iPhone, e o bit dela.
    private var resposta: (pacotes: [[UInt8]], seq: Bool)?
    private var consultasSemAck = 0
    private var fila: [[UInt8]] = []

    private var ausente = false
    private(set) var apdus = 0
    private var quedas: [Int: Queda] = [:]
    private var morreEm: Int?

    // A foto (storage/escalibur_imagem.py): sobrevive ao canal.
    private var imagemID: [UInt8] = []
    private var total = 0
    private(set) var recebidos = 0
    private var buffer: [UInt8] = []
    private(set) var completa = false
    /// Cada parte guardada: o deslocamento e o tamanho.
    private(set) var partes: [(offset: Int, bytes: Int)] = []
    /// Mensagens de foto lidas (decifradas), e as retransmissoes do iPhone que levaram o ACK de novo.
    private(set) var lidas = 0
    private(set) var repetidas = 0
    private(set) var toques = 0

    var guardada: [UInt8]? { completa ? buffer : nil }

    init(canal: UInt16, chaveDoAparelho: [UInt8], chaveDoHost: [UInt8]) {
        self.canal = canal
        cifra = NoiseTransport(sendKey: chaveDoAparelho, receiveKey: chaveDoHost)
    }

    func cai(no apdu: Int, _ queda: Queda) { quedas[apdu] = queda }
    func morreNo(_ apdu: Int) { morreEm = apdu }
    /// O iPhone achou o cartao de novo.
    func volta() {
        ausente = false
        toques += 1
    }
    /// Um canal novo com a credencial (o handshake de mentira do teste): o THP recomeca, a foto fica.
    func novoCanal(_ id: UInt16, chaveDoAparelho: [UInt8], chaveDoHost: [UInt8]) {
        canal = id
        cifra = NoiseTransport(sendKey: chaveDoAparelho, receiveKey: chaveDoHost)
        vivo = true
        esperaDoHost = false
        meuSeq = false
        montador = THPReassembler()
        recebendo = false
        resposta = nil
        fila = []
    }

    func transmit(_ command: [UInt8]) async throws -> [UInt8] {
        if ausente { throw ColdNFCError.movedAway }
        if command.starts(with: [0x00, 0xA4]) { return [0x01, 0xF4, 0x01, 0x00, UInt8(truncatingIfNeeded: toques), 0x90, 0x00] }
        apdus += 1
        if apdus == morreEm { vivo = false }
        let queda = quedas.removeValue(forKey: apdus)
        if queda == .antes {
            ausente = true
            throw ColdNFCError.movedAway
        }
        if command.count > 5 {
            let dados = Array(command[5..<(5 + Int(command[4]))])
            try trata(try ColdAPDU.padded(dados))
        }
        // A retransmissao do aparelho: a resposta sem ACK sai de novo com o campo presente e a fila vazia.
        if fila.isEmpty, let r = resposta {
            consultasSemAck += 1
            if consultasSemAck >= 4 {
                consultasSemAck = 0
                fila += r.pacotes
            }
        }
        var saida: [UInt8] = []
        if !fila.isEmpty { saida = ColdAPDU.trimmed(fila.removeFirst()) }
        let r = saida + (fila.isEmpty ? [0x90, 0x00] : [0x91, UInt8(min(fila.count, 0xFF))])
        if queda == .depois {
            ausente = true
            throw ColdNFCError.movedAway
        }
        return r
    }

    private func trata(_ pacote: [UInt8]) throws {
        let controle = pacote[0]
        let cid = UInt16(pacote[1]) << 8 | UInt16(pacote[2])
        guard cid == canal else { return }
        guard vivo else {
            if !THPControl.isContinuation(controle) {
                fila += try THPFrame(control: THPControl.transportError, channel: cid,
                                     data: [THPTransportErrorCode.unallocatedChannel.rawValue]).packets(packetSize: 244)
            }
            return
        }
        if THPControl.isAck(controle) {
            if let r = resposta, THPControl.ackSeq(controle) == r.seq { resposta = nil }
            return
        }
        if THPControl.isContinuation(controle) {
            guard recebendo else { return }
            try remonta(pacote)
            return
        }
        guard THPControl.isData(controle) else { return }
        let seq = THPControl.seq(controle)
        guard seq == esperaDoHost else {
            // Repetida: o nosso ACK se perdeu. Fora de uma remontagem, o ACK sai de novo.
            if !recebendo {
                repetidas += 1
                fila += try THPFrame(control: THPControl.ack(for: seq), channel: canal, data: []).packets(packetSize: 244)
            }
            return
        }
        // Meio-duplex da versao 2.0: com a resposta ainda sem ACK, inicio novo e ignorado.
        guard resposta == nil else { return }
        recebendo = true
        try remonta(pacote)
    }

    private func remonta(_ pacote: [UInt8]) throws {
        switch montador.push(pacote) {
        case .needMore: return
        case .discarded:
            recebendo = false
        case .frame(let quadro):
            recebendo = false
            let seq = THPControl.seq(quadro.control)
            esperaDoHost.toggle()
            fila += try THPFrame(control: THPControl.ack(for: seq), channel: canal, data: []).packets(packetSize: 244)
            let claro = try cifra.decrypt(quadro.data)
            let tipo = UInt16(claro[1]) << 8 | UInt16(claro[2])
            guard tipo == ColdMessageType.escaliburImagemEntregar.rawValue else { return }
            lidas += 1
            let estado = try entregar(ProtoReader(Array(claro[3...])))
            let saida = [claro[0], UInt8(ColdMessageType.escaliburImagemEstado.rawValue >> 8),
                         UInt8(ColdMessageType.escaliburImagemEstado.rawValue & 0xFF)] + estado
            let pacotes = try THPFrame(control: THPControl.encryptedTransport | (meuSeq ? THPControl.seqBit : 0), channel: canal,
                                       data: try cifra.encrypt(saida)).packets(packetSize: 244)
            resposta = (pacotes, meuSeq)
            meuSeq.toggle()
            consultasSemAck = 0
            fila += pacotes
        }
    }

    /// `imagem_entregar.py`, so o caminho que o teste usa.
    private func entregar(_ r: ProtoReader) throws -> [UInt8] {
        let id = try r.bytes(1) ?? []
        let totalPedido = Int(try r.uint(2) ?? 0)
        let deslocamento = Int(try r.uint(3) ?? 0)
        let dados = try r.bytes(4) ?? []
        func estado(_ s: ColdOrderWire.Situation, _ n: Int? = nil) -> [UInt8] {
            var w = ProtoWriter()
            w.bytes(1, id)
            w.uint(2, UInt64(s.rawValue))
            if let n { w.uint(3, UInt64(n)) }
            return w.bytes
        }
        if imagemID.isEmpty {
            if dados.isEmpty { return estado(.empty) }
            guard deslocamento == 0 else { return estado(.invalid) }
            imagemID = id
            total = totalPedido
            recebidos = 0
            buffer = []
        } else if id != imagemID {
            return estado(.busy)
        } else if completa {
            return estado(.complete, total)
        }
        if !dados.isEmpty && deslocamento == recebidos {
            guard dados.count <= ColdPictureFormat.maximumPartSize, recebidos + dados.count <= total else { return estado(.invalid) }
            buffer += dados
            partes.append((recebidos, dados.count))
            recebidos += dados.count
        }
        if recebidos < total { return estado(.receiving, recebidos) }
        guard Hash.sha256(buffer) == imagemID else { return estado(.invalid) }
        completa = true
        return estado(.complete, total)
    }
}

/// Quem segura o iPhone: a cada toque que cai, encosta de novo um pouco depois (a mesma folha achando a etiqueta).
actor MaoDaFoto {
    private let cartao: CartaoDaFoto
    private var transporte: ColdTapTransport?
    private(set) var quedas = 0
    private(set) var etapas: [ColdTapStage] = []

    init(cartao: CartaoDaFoto) { self.cartao = cartao }

    func liga(_ t: ColdTapTransport) { transporte = t }

    func encosta() async throws {
        guard let transporte else { return }
        await cartao.volta()
        try await transporte.attach(cartao)
    }

    func etapa(_ e: ColdTapStage) {
        etapas.append(e)
        guard case .interrupted = e else { return }
        quedas += 1
        Task {
            try await Task.sleep(for: .milliseconds(5))
            try await self.encosta()
        }
    }
}

/// Os handshakes de mentira: cada `connect` da foto vira um canal novo no cartao, com chaves novas.
actor Canais {
    private(set) var abertos = 0
    func abre(_ device: ColdDevice, _ cartao: CartaoDaFoto) async throws {
        abertos += 1
        let id = UInt16(0x3000 + abertos)
        let host = try ColdCrypto.randomBytes(32), aparelho = try ColdCrypto.randomBytes(32)
        await cartao.novoCanal(id, chaveDoAparelho: aparelho, chaveDoHost: host)
        let props = try ColdDeviceProperties(encoded: Hex.decode("0A04543357311000180220012802")!)
        await device.assumeReadyChannel(id, sendKey: host, receiveKey: aparelho, handshakeHash: try ColdCrypto.randomBytes(32),
                                        properties: props)
    }
}

actor ProgressoDaFoto {
    private(set) var pontos: [ColdPictureProgress] = []
    func anota(_ p: ColdPictureProgress) { pontos.append(p) }
}

@Suite("Carteira fria: a foto por toques, com o iPhone mexendo no meio", .serialized)
struct ColdPictureTapTests {
    struct Bancada {
        let flow: ColdTapFlow
        let device: ColdDevice
        let cartao: CartaoDaFoto
        let mao: MaoDaFoto
        let canais: Canais
        let progresso: ProgressoDaFoto
    }

    static func bancada() async throws -> Bancada {
        let cartao = CartaoDaFoto(canal: 0, chaveDoAparelho: [UInt8](repeating: 0, count: 32), chaveDoHost: [UInt8](repeating: 0, count: 32))
        let mao = MaoDaFoto(cartao: cartao)
        let flow = ColdTapFlow(purpose: .sendPicture, pollInterval: .milliseconds(1)) { await mao.etapa($0) }
        await mao.liga(flow.transport)
        let device = ColdDevice(transport: flow.transport, credentials: CredenciaisEmMemoria(),
                                host: ColdHostIdentity(hostName: "iPhone", appName: "Escalibur Wallet"), interaction: flow)
        var t = ColdDevice.LinkTiming()
        t.firstAckWait = .milliseconds(40)
        t.maxAckWait = .milliseconds(80)
        t.quickResponse = .seconds(3)
        t.userResponse = .seconds(10)
        await device.useTiming(t)
        return Bancada(flow: flow, device: device, cartao: cartao, mao: mao, canais: Canais(), progresso: ProgressoDaFoto())
    }

    static func envia(_ b: Bancada, _ foto: ColdPreparedPicture) async throws -> ColdPictureDelivery {
        try await b.mao.encosta()
        let canais = b.canais, cartao = b.cartao, progresso = b.progresso
        return try await b.flow.sendPicture(foto, device: b.device, connect: { try await canais.abre($0, cartao) }) {
            await progresso.anota($0)
        }
    }

    static let foto: ColdPreparedPicture = {
        let jpeg = (0..<29_500).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
        return ColdPreparedPicture(jpeg: jpeg, id: Hash.sha256(jpeg), quality: 75)
    }()

    @Test("sem queda: um canal, partes de 4000 B em ordem, e o progresso so com o que o aparelho confirmou")
    func semQueda() async throws {
        let b = try await Self.bancada()
        #expect(try await Self.envia(b, Self.foto) == .complete)
        #expect(await b.cartao.guardada == Self.foto.jpeg)
        #expect(await b.canais.abertos == 1)
        let partes = await b.cartao.partes
        #expect(partes.count == ColdPictureFormat.parts(Self.foto.jpeg.count))
        #expect(partes.map(\.bytes).allSatisfy { $0 <= ColdPictureFormat.partSize })
        #expect(zip(partes, partes.dropFirst()).allSatisfy { $0.offset + $0.bytes == $1.offset })
        let pontos = await b.progresso.pontos
        #expect(pontos.map(\.received) == pontos.map(\.received).sorted())
        #expect(pontos.map(\.part) == Array(1...partes.count) + [partes.count])
        #expect(pontos.filter(\.finalCheck).map(\.part) == [partes.count])
        #expect(pontos.last?.done == true && pontos.dropLast().allSatisfy { !$0.done })
        // 29.500 B em partes de 4000: 17 pacotes cada, 8 partes; a ultima de 1.500 B.
        #expect(await b.cartao.apdus < 8 * 17 + 8 * 6 + 10)
    }

    @Test("o iPhone mexe no meio (o APDU nao chega, ou a resposta se perde), em qualquer ponto: mesmo canal, a foto inteira",
          arguments: [CartaoDaFoto.Queda.antes, .depois])
    func quedaEmQualquerPonto(_ queda: CartaoDaFoto.Queda) async throws {
        // Contar os APDUs de uma entrega sem queda, e derrubar um a cada tantos, do primeiro ao ultimo (o ACK final incluido).
        let limpa = try await Self.bancada()
        _ = try await Self.envia(limpa, Self.foto)
        let n = await limpa.cartao.apdus
        for ponto in Array(stride(from: 1, through: n, by: 5)) + [n - 1, n] {
            let b = try await Self.bancada()
            await b.cartao.cai(no: ponto, queda)
            #expect(try await Self.envia(b, Self.foto) == .complete, "queda no APDU \(ponto) de \(n)")
            #expect(await b.cartao.guardada == Self.foto.jpeg, "queda no APDU \(ponto)")
            // Nenhum handshake de novo: a parte segue pela retransmissao do THP no mesmo canal.
            #expect(await b.canais.abertos == 1, "queda no APDU \(ponto)")
            #expect(await b.mao.quedas == 1, "queda no APDU \(ponto)")
            let partes = await b.cartao.partes
            #expect(zip(partes, partes.dropFirst()).allSatisfy { $0.offset + $0.bytes == $1.offset })
            let recebidos = await b.progresso.pontos.map(\.received)
            #expect(recebidos == recebidos.sorted())
        }
    }

    @Test("quedas seguidas, uma em cada parte: segue ate o fim, sem handshake de novo")
    func variasQuedas() async throws {
        let b = try await Self.bancada()
        for (i, ponto) in [3, 20, 41, 60, 77, 99, 118].enumerated() {
            await b.cartao.cai(no: ponto, i.isMultiple(of: 2) ? .antes : .depois)
        }
        #expect(try await Self.envia(b, Self.foto) == .complete)
        #expect(await b.cartao.guardada == Self.foto.jpeg)
        #expect(await b.canais.abertos == 1)
        #expect(await b.mao.quedas == 7)
    }

    @Test("o canal morre no aparelho no meio (a tela fechou e abriu): um canal novo, e a foto segue do recebidos")
    func canalMorre() async throws {
        let b = try await Self.bancada()
        await b.cartao.morreNo(60)
        #expect(try await Self.envia(b, Self.foto) == .complete)
        #expect(await b.cartao.guardada == Self.foto.jpeg)
        #expect(await b.canais.abertos == 2)
        // Nada mandado de novo do que o aparelho ja tinha: as partes continuam em ordem, sem repetir.
        let partes = await b.cartao.partes
        #expect(partes.count == ColdPictureFormat.parts(Self.foto.jpeg.count))
        #expect(zip(partes, partes.dropFirst()).allSatisfy { $0.offset + $0.bytes == $1.offset })
    }

    @Test("o canal morre de novo a cada canal novo: desiste depois de 2 canais novos, sem laco")
    func canalMorreSempre() async throws {
        let b = try await Self.bancada()
        await b.cartao.morreNo(2)
        let cartao = b.cartao
        let canais = b.canais
        // Cada canal novo morre logo no primeiro pacote dele.
        let connect: @Sendable (ColdDevice) async throws -> Void = { device in
            try await canais.abre(device, cartao)
            await cartao.morreNo(await cartao.apdus + 1)
        }
        try await b.mao.encosta()
        await #expect(throws: ColdError.self) {
            _ = try await b.flow.sendPicture(Self.foto, device: b.device, connect: connect) { _ in }
        }
        #expect(await b.canais.abertos == 1 + ColdTapFlow.pictureReconnects)
    }

    @Test("so o canal perdido abre outro: o aparelho bloqueado e a resposta dele voltam como sempre")
    func soCanalPerdido() {
        #expect(ColdTapFlow.channelLost(ColdError.transport(.unallocatedChannel)))
        #expect(ColdTapFlow.channelLost(ColdError.transport(.decryptionFailed)))
        #expect(ColdTapFlow.channelLost(ColdError.noAcknowledgement))
        #expect(!ColdTapFlow.channelLost(ColdError.transport(.deviceLocked)))
        #expect(!ColdTapFlow.channelLost(ColdError.wrongDevice))
        #expect(!ColdTapFlow.channelLost(ColdError.notPaired))
        #expect(!ColdTapFlow.channelLost(ColdNFCError.movedAway))
        #expect(!ColdTapFlow.channelLost(CancellationError()))
    }

    @Test("o progresso: a parte conta em 4000 B, a conferencia so na ultima, e uma retomada de 8000 B (app antigo) segue certa")
    func progresso() {
        let p = ColdPictureProgress(received: 0, total: 29_500)
        #expect(p.parts == 8 && p.part == 1 && !p.finalCheck && !p.done)
        #expect(ColdPictureProgress(received: 24_000, total: 29_500).part == 7)
        let ultima = ColdPictureProgress(received: 28_000, total: 29_500)
        #expect(ultima.part == 8 && ultima.finalCheck)
        let fim = ColdPictureProgress(received: 29_500, total: 29_500)
        #expect(fim.part == 8 && fim.done && !fim.finalCheck)
        // Um aparelho com 8000 B de um envio antigo (partes de 8000): segue da parte 3.
        #expect(ColdPictureProgress(received: 8000, total: 29_500).part == 3)
        #expect(ColdPictureProgress(received: 100, total: 100).parts == 1)
    }
}
