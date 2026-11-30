import EscaliburCore
import Foundation
import Testing
@testable import EscaliburCold

/// Um aparelho de mentira do outro lado do NFC, ja depois do handshake: o THP de um canal (ACK, bit de sequencia,
/// duplicata), o transporte cifrado e o lado do aparelho no pareamento por codigo. Imita o firmware de 27/11/2026: o ACK
/// do `ThpPairingRequest` so nasce quando o Python le o pedido, e o `Approved` so fica na fila depois de o dono digitar o
/// PIN e segurar "Conectar" (entre um toque e outro).
actor AparelhoDeToque: ColdAPDUChannel {
    /// Como o cartao se comporta no toque atual, a partir do proximo pedido novo do host.
    enum Toque: Sendable {
        /// Aceita tudo e responde na hora.
        case normal
        /// Aceita o pedido inteiro (90 00) e cala antes do ACK (o aparelho monta a tela do PIN): cada APDU seguinte falha.
        case calaDepoisDoPedido(ColdNFCError)
        /// O APDU do pedido falha antes de chegar (nada foi aceito), e o toque acaba.
        case perdeOPedido(ColdNFCError)
        /// O pedido chega e o aparelho o processa, mas a resposta do APDU se perde (sem SW): o iPhone ve erro.
        case perdeOSW(ColdNFCError)
        /// Pedido em mais de um pacote: o primeiro entra (90 00), o APDU do segundo falha antes de chegar, e o toque acaba.
        case perdeOSegundoPacote(ColdNFCError)
    }

    let canal: UInt16
    let handshakeHash: [UInt8]
    let aparelhoEstatica: [UInt8]
    private var cifra: NoiseTransport
    private var toque: Toque = .normal
    private var calado: ColdNFCError?
    private var fila: [[UInt8]] = []
    /// O que so sai no proximo toque (o ACK que ficou na fila do cartao fechado, e o Approved depois do dono).
    private var proximoToque: [[UInt8]] = []
    private var montador = THPReassembler()
    private var esperaDoHost = false
    private var meuSeq = false
    private let segredo: [UInt8]
    private let escalar: [UInt8]
    private(set) var codigo: String?
    /// Os pedidos que o aparelho leu (decifrou), na ordem; uma retransmissao nao entra.
    private(set) var lidos: [UInt16] = []
    /// Retransmissoes do host que levaram o ACK repetido ("Bad seq bit, resending last ACK").
    private(set) var repetidos = 0
    private(set) var toques = 0

    init(canal: UInt16, chaveDoAparelho: [UInt8], chaveDoHost: [UInt8], handshakeHash: [UInt8], aparelhoEstatica: [UInt8]) throws {
        self.canal = canal
        self.handshakeHash = handshakeHash
        self.aparelhoEstatica = aparelhoEstatica
        cifra = NoiseTransport(sendKey: chaveDoAparelho, receiveKey: chaveDoHost)
        segredo = try ColdCrypto.randomBytes(16)
        escalar = try ColdCrypto.randomBytes(32)
    }

    /// O iPhone encosta de novo: o cartao volta a responder, e o que ficou para o proximo toque entra na fila.
    func novoToque(_ t: Toque) {
        toque = t
        calado = nil
        fila += proximoToque
        proximoToque = []
        toques += 1
    }

    func transmit(_ command: [UInt8]) async throws -> [UInt8] {
        if let calado { throw calado }
        if command.starts(with: [0x00, 0xA4]) { return [0x01, 0xF4, 0x01, 0x00, UInt8(toques), 0x90, 0x00] }
        var aceitouPedido = false
        if command.count > 5 {
            let dados = Array(command[5..<(5 + Int(command[4]))])
            let pacote = try ColdAPDU.padded(dados)
            if case .perdeOPedido(let erro) = toque, ehPedidoNovo(pacote) {
                calado = erro
                throw erro
            }
            if case .perdeOSegundoPacote(let erro) = toque, pacote[0] == 0x80 {
                calado = erro
                throw erro
            }
            if case .frame(let quadro) = montador.push(pacote) { aceitouPedido = try trata(quadro) }
            if aceitouPedido, case .perdeOSW(let erro) = toque {
                calado = erro
                throw erro
            }
            if aceitouPedido, case .calaDepoisDoPedido(let erro) = toque {
                calado = erro
                return [0x90, 0x00]
            }
        }
        guard !fila.isEmpty else { return [0x90, 0x00] }
        let saida = ColdAPDU.trimmed(fila.removeFirst())
        return saida + (fila.isEmpty ? [0x90, 0x00] : [0x91, UInt8(min(fila.count, 0xFF))])
    }

    /// Um pacote inicial de mensagem cifrada com o bit que o aparelho espera (nao e retransmissao).
    private func ehPedidoNovo(_ pacote: [UInt8]) -> Bool {
        THPControl.isData(pacote[0]) && THPControl.seq(pacote[0]) == esperaDoHost
    }

    /// true quando era um pedido novo, lido agora.
    private func trata(_ quadro: THPFrame) throws -> Bool {
        guard quadro.channel == canal, THPControl.isData(quadro.control) else { return false }
        let seq = THPControl.seq(quadro.control)
        let ack = try THPFrame(control: THPControl.ack(for: seq), channel: canal, data: []).packets(packetSize: 244)[0]
        guard seq == esperaDoHost else {
            repetidos += 1
            fila.append(ack)
            return false
        }
        esperaDoHost.toggle()
        let claro = try cifra.decrypt(quadro.data)
        let tipo = UInt16(claro[1]) << 8 | UInt16(claro[2])
        let corpo = Array(claro[3...])
        lidos.append(tipo)
        switch ColdMessageType(rawValue: tipo) {
        case .thpPairingRequest:
            // O ACK so sai quando o Python le; calado, fica na fila do cartao fechado ate o proximo toque.
            if case .calaDepoisDoPedido = toque { proximoToque.append(ack) } else { fila.append(ack) }
            // O Approved so existe depois do PIN e do "Conectar" no aparelho, com o iPhone afastado.
            proximoToque += try mensagem(.thpPairingRequestApproved) { _ in }
        case .thpSelectMethod:
            fila.append(ack)
            let compromisso = ColdCrypto.sha256(segredo)
            fila += try mensagem(.thpCodeEntryCommitment) { $0.bytes(1, compromisso) }
        case .thpCodeEntryChallenge:
            fila.append(ack)
            let r = try ProtoReader(corpo)
            let desafio = try r.required(1, r.bytes)
            let codigo = ColdDevice.codeEntryCode(handshakeHash: handshakeHash, secret: segredo, challenge: desafio)
            self.codigo = codigo
            let gerador = CPace.generator(code: Array(codigo.utf8), handshakeHash: handshakeHash)
            let publica = try ColdCrypto.x25519(scalar: escalar, point: gerador)
            fila += try mensagem(.thpCodeEntryCpaceTrezor) { $0.bytes(1, publica) }
        case .thpCodeEntryCpaceHostTag:
            fila.append(ack)
            let segredo = self.segredo
            fila += try mensagem(.thpCodeEntrySecret) { $0.bytes(1, segredo) }
        case .thpCredentialRequest:
            fila.append(ack)
            let estatica = aparelhoEstatica
            fila += try mensagem(.thpCredentialResponse) { $0.bytes(1, estatica); $0.bytes(2, [0xC0, 0xFF, 0xEE]) }
        case .thpEndRequest:
            fila.append(ack)
            fila += try mensagem(.thpEndResponse) { _ in }
        default:
            fila.append(ack)
        }
        return true
    }

    private func mensagem(_ tipo: ColdMessageType, _ corpo: (inout ProtoWriter) -> Void) throws -> [[UInt8]] {
        var w = ProtoWriter()
        corpo(&w)
        let claro = [0, UInt8(tipo.rawValue >> 8), UInt8(tipo.rawValue & 0xFF)] + w.bytes
        let cifrado = try cifra.encrypt(claro)
        let quadro = THPFrame(control: THPControl.encryptedTransport | (meuSeq ? THPControl.seqBit : 0), channel: canal, data: cifrado)
        meuSeq.toggle()
        return try quadro.packets(packetSize: 244)
    }
}

/// O dono de mentira: le a tela do app e faz o que ela pede, com o cartao se comportando como `roteiro` manda a cada toque.
actor DonoDoToque {
    private(set) var etapas: [ColdTapStage] = []
    private var roteiro: [AparelhoDeToque.Toque]
    private let aparelho: AparelhoDeToque
    private var flow: ColdTapFlow?

    init(aparelho: AparelhoDeToque, roteiro: [AparelhoDeToque.Toque]) {
        self.aparelho = aparelho
        self.roteiro = roteiro
    }

    func liga(_ flow: ColdTapFlow) { self.flow = flow }

    /// Encosta, com o comportamento do proximo toque do roteiro (depois dele, `normal`).
    func encosta() async throws {
        guard let flow else { return }
        let proximo = roteiro.isEmpty ? .normal : roteiro.removeFirst()
        await aparelho.novoToque(proximo)
        try await flow.transport.attach(aparelho)
    }

    /// Como a tela do app: cada etapa e o que o dono faz. Os toques seguintes vem um pouco depois, como na mao (depois do
    /// prazo do ACK, para a retransmissao do THP sair no toque novo, como no aparelho real).
    func etapa(_ e: ColdTapStage) {
        etapas.append(e)
        switch e {
        case .confirmOnDevice, .interrupted, .allowOnDevice:
            Task {
                try await Task.sleep(for: .milliseconds(200))
                try await self.encosta()
            }
        case .enterCode:
            Task {
                guard let codigo = await self.aparelho.codigo, let flow = await self.flow else { return }
                await flow.provideCode(codigo)
            }
        case .tap(let step) where step > 1:
            Task {
                try await Task.sleep(for: .milliseconds(20))
                try await self.encosta()
            }
        case .tap:
            break
        }
    }
}

@Suite("Carteira fria: o toque que cai depois de o pedido do dono ter sido aceito", .serialized)
struct ColdTapHandoverTests {
    struct Bancada {
        let flow: ColdTapFlow
        let device: ColdDevice
        let aparelho: AparelhoDeToque
        let dono: DonoDoToque
        let credenciais: CredenciaisEmMemoria
        let mascarada: [UInt8]
        let efemera: [UInt8]
    }

    /// Um canal ja cifrado (como depois do handshake do toque 1) entre o app e o aparelho de mentira.
    static func bancada(_ roteiro: [AparelhoDeToque.Toque], hostName: String = "iPhone") async throws -> Bancada {
        let canal: UInt16 = 0x2A2B
        let chaveHost = try ColdCrypto.randomBytes(32), chaveAparelho = try ColdCrypto.randomBytes(32)
        let hash = try ColdCrypto.randomBytes(32)
        let estatica = try ColdCrypto.x25519PublicKey(scalar: try ColdCrypto.randomBytes(32))
        let efemera = try ColdCrypto.x25519PublicKey(scalar: try ColdCrypto.randomBytes(32))
        let mascarada = try ColdCrypto.x25519(scalar: ColdCrypto.sha256(estatica + efemera), point: estatica)
        let aparelho = try AparelhoDeToque(canal: canal, chaveDoAparelho: chaveAparelho, chaveDoHost: chaveHost, handshakeHash: hash,
                                           aparelhoEstatica: estatica)
        let dono = DonoDoToque(aparelho: aparelho, roteiro: roteiro)
        let flow = ColdTapFlow(purpose: .pairing, pollInterval: .milliseconds(2)) { await dono.etapa($0) }
        await dono.liga(flow)
        let credenciais = CredenciaisEmMemoria()
        let device = ColdDevice(transport: flow.transport, credentials: credenciais, host: ColdHostIdentity(hostName: hostName, appName: "Escalibur Wallet"),
                                interaction: flow)
        var t = ColdDevice.LinkTiming()
        t.firstAckWait = .milliseconds(60)
        t.maxAckWait = .milliseconds(120)
        t.quickResponse = .seconds(2)
        t.userResponse = .seconds(5)
        t.userStepLinger = .milliseconds(80)
        await device.useTiming(t)
        // As propriedades do vetor 9.2 (T3W1, so CodeEntry).
        let props = try ColdDeviceProperties(encoded: Hex.decode("0A04543357311000180220012802")!)
        await device.assumeEncryptedChannel(canal, sendKey: chaveHost, receiveKey: chaveAparelho, handshakeHash: hash, properties: props)
        return Bancada(flow: flow, device: device, aparelho: aparelho, dono: dono, credenciais: credenciais, mascarada: mascarada, efemera: efemera)
    }

    /// O pareamento por codigo inteiro (toques 1 a 3) e o ThpEndRequest, como `connect` faz depois do handshake.
    static func pareia(_ b: Bancada) async throws -> ColdPairingRecord {
        let hostStatic = try SecureBytes.random(count: 32)
        let registro = try await b.device.pairByCode(hostStatic: hostStatic, maskedStaticKey: b.mascarada, deviceEphemeralKey: b.efemera)
        _ = try await b.device.call(session: 0, ColdRequests.endRequest, expecting: .thpEndResponse)
        await b.flow.transport.endTap(.completed)
        return registro
    }

    @Test("Toque 1: o pedido foi aceito inteiro e o cartao calou antes do ACK; vira Confirme no aparelho, e o toque 2 recupera o ACK",
          arguments: [ColdNFCError.noResponse, ColdNFCError.movedAway])
    func quietAfterAcceptedRequest(_ erro: ColdNFCError) async throws {
        let b = try await Self.bancada([.calaDepoisDoPedido(erro)])
        try await b.dono.encosta()
        let registro = try await Self.pareia(b)

        let etapas = await b.dono.etapas
        // Nenhuma tela de problema; "Confirme no aparelho" uma vez so, logo no toque 1; depois o codigo e o toque 3.
        #expect(etapas == [.confirmOnDevice(step: 2, screen: "pairing"), .enterCode(step: 3), .tap(step: 3)], "\(etapas)")
        let registros = await b.flow.records()
        #expect(registros.map(\.step) == [1, 2, 3])
        #expect(registros.map(\.outcome) == [.completed, .completed, .completed])
        // O pedido foi lido uma vez; a retransmissao do toque 2 levou o ACK repetido, e o resto seguiu no mesmo toque.
        #expect(await b.aparelho.lidos.first == ColdMessageType.thpPairingRequest.rawValue)
        #expect(await b.aparelho.lidos.filter { $0 == ColdMessageType.thpPairingRequest.rawValue }.count == 1)
        #expect(await b.aparelho.repetidos == 1)
        #expect(await b.aparelho.toques == 3)
        #expect(registro.deviceStaticPublicKey == b.aparelho.aparelhoEstatica)
        #expect(try await b.credenciais.pairingRecords().count == 1)
    }

    @Test("Falha no meio do envio (o segundo pacote do pedido sem SW de sucesso): continua o erro de hoje, e o toque seguinte segue",
          arguments: [ColdNFCError.noResponse, ColdNFCError.movedAway])
    func failureWhileSending(_ erro: ColdNFCError) async throws {
        // Um nome comprido leva o ThpPairingRequest a dois pacotes de 244 B.
        let b = try await Self.bancada([.perdeOSegundoPacote(erro)], hostName: String(repeating: "iPhone do dono ", count: 20))
        try await b.dono.encosta()
        let registro = try await Self.pareia(b)

        let etapas = await b.dono.etapas
        // Toque 1: o pedido nao entrou inteiro, entao e a tela de problema e o mesmo toque 1 de novo. No toque seguinte o
        // resto entra, o aparelho manda o ACK e segura o cartao (firmware corrigido): o app espera um pouco por uma resposta
        // que ja estivesse na fila, nada vem, e o toque acaba pedindo a confirmacao.
        #expect(etapas == [.interrupted(erro, step: 1), .confirmOnDevice(step: 2, screen: "pairing"), .enterCode(step: 3), .tap(step: 3)],
                "\(etapas)")
        let registros = await b.flow.records()
        #expect(registros.map(\.outcome) == [erro.tapOutcome, .completed, .completed, .completed])
        #expect(registros.map(\.step) == [1, 1, 2, 3])
        #expect(await b.aparelho.lidos.filter { $0 == ColdMessageType.thpPairingRequest.rawValue }.count == 1)
        #expect(registro.deviceStaticPublicKey == b.aparelho.aparelhoEstatica)
    }

    @Test("O APDU do pedido falha antes de chegar: erro no toque 1, como hoje; o toque seguinte entrega e pede a confirmacao")
    func requestLostBeforeArriving() async throws {
        let b = try await Self.bancada([.perdeOPedido(.noResponse)])
        try await b.dono.encosta()
        _ = try await Self.pareia(b)
        let etapas = await b.dono.etapas
        #expect(etapas == [.interrupted(.noResponse, step: 1), .confirmOnDevice(step: 2, screen: "pairing"), .enterCode(step: 3), .tap(step: 3)],
                "\(etapas)")
        #expect(await b.flow.records().map(\.outcome) == [.noResponse, .completed, .completed, .completed])
        #expect(await b.aparelho.repetidos == 0)
    }

    @Test("O pedido chegou mas o SW se perdeu: erro no toque 1; o dono confirmou no aparelho e, no toque seguinte, o app segue sem pedir de novo")
    func responseLostThenOwnerConfirmed() async throws {
        let b = try await Self.bancada([.perdeOSW(.movedAway)])
        try await b.dono.encosta()
        let registro = try await Self.pareia(b)

        let etapas = await b.dono.etapas
        // Sem SW nao da para saber se chegou: o toque 1 e erro, como hoje. Mas o aparelho ja tinha o pedido; no toque
        // seguinte o ACK repetido e o Approved estao na fila, e o app vai direto ao codigo, sem um "Confirme no aparelho"
        // que o aparelho nao esta mostrando.
        #expect(etapas == [.interrupted(.movedAway, step: 1), .enterCode(step: 2), .tap(step: 2)], "\(etapas)")
        let registros = await b.flow.records()
        #expect(registros.map(\.outcome) == [.movedAway, .completed, .completed])
        #expect(await b.aparelho.repetidos == 1)
        #expect(registro.deviceStaticPublicKey == b.aparelho.aparelhoEstatica)
    }

    @Test("Mensagem em dois pacotes: o segundo sem SW de sucesso nao conta como entregue, nem se o cartao calar depois")
    func partialFrameIsNotDelivered() async throws {
        let avisos = Avisos()
        let entregues = EntreguesAoDono()
        let t = ColdTapTransport(pollInterval: .milliseconds(2), onTapEnded: { await avisos.toque($0) },
                                 onInterrupted: { await avisos.interrupcao($0) }, onHandedOver: { await entregues.anota($0) })
        // O segundo EXCHANGE (o segundo pacote) cai; depois o cartao fica mudo.
        try await t.attach(CartaoFalso(caiNoComando: 3))
        await t.userStepAttemptWillSend(.approvePairing)
        let envio = Task {
            try await t.send(ColdTapTransportTests.pacote(0x04, [0x01]))
            try await t.send(ColdTapTransportTests.pacote(0x80, [0x02]))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await avisos.interrupcoes == [.movedAway])
        #expect(await avisos.toques.map(\.outcome) == [.movedAway])
        #expect(await entregues.passos.isEmpty)
        // O segundo pacote vai no toque seguinte: o envio ficou dividido em dois toques e nao conta como entregue.
        let segundo = CartaoFalso(caiNoComando: 3)
        try await t.attach(segundo)
        try await envio.value
        await t.userStepAttemptSent()
        await #expect(throws: ColdTransportError.self) { _ = try await t.receive(timeout: .milliseconds(40)) }
        #expect(await avisos.interrupcoes == [.movedAway, .movedAway])
        #expect(await entregues.passos.isEmpty)
        #expect(await t.userStepSettle() == .acknowledgedInLaterTap)
    }

    @Test("Pedido entregue inteiro, sem ACK no prazo, e a retransmissao no mesmo toque cai: o pedido ja estava no aparelho")
    func retransmissionInSameTapFails() async throws {
        let avisos = Avisos()
        let entregues = EntreguesAoDono()
        let t = ColdTapTransport(pollInterval: .milliseconds(2), onTapEnded: { await avisos.toque($0) },
                                 onInterrupted: { await avisos.interrupcao($0) }, onHandedOver: { await entregues.anota($0) })
        // SELECT, o pedido (aceito) e a retransmissao, que cai.
        try await t.attach(CartaoFalso(caiNoComando: 3))
        await t.userStepAttemptWillSend(.approvePairing)
        try await t.send(ColdTapTransportTests.pacote(0x04, [0x01]))
        await t.userStepAttemptSent()
        await t.userStepAttemptWillSend(.approvePairing)
        let retransmissao = Task { try await t.send(ColdTapTransportTests.pacote(0x04, [0x01])) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await avisos.interrupcoes.isEmpty)
        #expect(await entregues.passos == [.approvePairing])
        #expect(await avisos.toques.map(\.outcome) == [.completed])
        retransmissao.cancel()
        #expect(await t.userStepSettle() == .handedOver)
    }

    @Test("Prazo do iOS ou a folha fechada pelo dono depois do pedido aceito: nao e o aparelho calando, continua como hoje")
    func timeoutIsNotHandedOver() async throws {
        let avisos = Avisos()
        let entregues = EntreguesAoDono()
        let t = ColdTapTransport(pollInterval: .milliseconds(2), onTapEnded: { await avisos.toque($0) },
                                 onInterrupted: { await avisos.interrupcao($0) }, onHandedOver: { await entregues.anota($0) })
        try await t.attach(CartaoFalso())
        await t.userStepAttemptWillSend(.approvePairing)
        try await t.send(ColdTapTransportTests.pacote(0x04, [0x01]))
        await t.userStepAttemptSent()
        await t.sessionEnded(.sessionTimedOut)
        #expect(await avisos.interrupcoes == [.sessionTimedOut])
        #expect(await entregues.passos.isEmpty)
        #expect(await t.userStepSettle() == .acknowledged)

        // E o caso certo pelo mesmo caminho do sistema: etiqueta perdida depois do pedido aceito.
        try await t.attach(CartaoFalso())
        await t.userStepAttemptWillSend(.approvePairing)
        try await t.send(ColdTapTransportTests.pacote(0x04, [0x01]))
        await t.userStepAttemptSent()
        await t.sessionEnded(.movedAway)
        #expect(await avisos.interrupcoes == [.sessionTimedOut])
        #expect(await entregues.passos == [.approvePairing])
        #expect(await avisos.toques.map(\.outcome) == [.timedOut, .completed])
        #expect(await t.userStepSettle() == .handedOver)
    }
}

actor EntreguesAoDono {
    private(set) var passos: [ColdUserStep] = []
    func anota(_ p: ColdUserStep) { passos.append(p) }
}
