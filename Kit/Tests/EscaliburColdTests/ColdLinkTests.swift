import EscaliburCore
import Foundation
import Testing
@testable import EscaliburCold

/// Um meio que perde e repete pacotes de proposito: o "aparelho" e um roteiro que responde a cada pacote do host.
private actor MeioRoteirizado: ColdTransport {
    nonisolated let packetSize = 64
    private var fila: [[UInt8]] = []
    private(set) var enviados: [[UInt8]] = []
    private let roteiro: @Sendable (_ pacote: [UInt8], _ numero: Int) -> [[UInt8]]

    init(roteiro: @escaping @Sendable (_ pacote: [UInt8], _ numero: Int) -> [[UInt8]]) {
        self.roteiro = roteiro
    }

    func entrega(_ pacotes: [[UInt8]]) { fila += pacotes }

    func send(_ packet: [UInt8]) async throws {
        enviados.append(packet)
        fila += roteiro(packet, enviados.count)
    }

    func receive(timeout: Duration) async throws -> [UInt8] {
        let limite = ContinuousClock.now + timeout
        while fila.isEmpty {
            guard ContinuousClock.now < limite else { throw ColdTransportError.timeout }
            try await Task.sleep(for: .milliseconds(2))
        }
        return fila.removeFirst()
    }
}

private struct SemCredenciais: ColdCredentialStore {
    func pairingRecords() async throws -> [ColdPairingRecord] { [] }
    func save(_ record: ColdPairingRecord) async throws {}
    func remove(deviceStaticPublicKey: [UInt8]) async throws {}
}

private struct NinguemNaTela: ColdInteraction {
    func deviceIsWaitingForUser(_ request: ColdButtonRequest, channel: UInt16) async {}
    func pairingCode(channel: UInt16) async throws -> String { "000000" }
}

private func quadro(_ control: UInt8, _ data: [UInt8] = [], canal: UInt16 = 0x1234) -> [UInt8] {
    try! THPFrame(control: control, channel: canal, data: data).packets(packetSize: 64)[0]
}

private func aparelho(_ meio: MeioRoteirizado) async -> ColdDevice {
    let d = ColdDevice(transport: meio, credentials: SemCredenciais(), host: ColdHostIdentity(hostName: "h", appName: "a"),
                       interaction: NinguemNaTela())
    var t = ColdDevice.LinkTiming()
    t.firstAckWait = .milliseconds(40)
    t.maxAckWait = .milliseconds(80)
    t.maxRetransmissions = 4
    t.quickResponse = .milliseconds(400)
    await d.useTiming(t)
    await d.assumeChannel(0x1234)
    return d
}

@Suite("Carteira fria: ACK, retransmissao e duplicatas (camada 2)")
struct ColdLinkTests {
    @Test("Sem ACK, retransmite o mesmo pacote; com o ACK do bit certo, segue e troca o bit")
    func retransmite() async throws {
        // O primeiro envio se perde; o segundo recebe ACK0.
        let meio = MeioRoteirizado { _, n in n == 2 ? [quadro(THPControl.ack(for: false))] : [] }
        let d = await aparelho(meio)
        try await d.sendReliable(kind: THPControl.encryptedTransport, payload: [1, 2, 3])
        let enviados = await meio.enviados
        #expect(enviados.count == 2 && enviados[0] == enviados[1])
        #expect(enviados[0][0] == THPControl.encryptedTransport)  // bit de sequencia 0, bit de ACK 0 (sem piggybacking)
        #expect(await d.syncSend == true)
    }

    @Test("ACK com o bit errado nao conta")
    func ackErrado() async throws {
        let meio = MeioRoteirizado { _, n in n == 1 ? [quadro(THPControl.ack(for: true))] : (n == 2 ? [quadro(THPControl.ack(for: false))] : []) }
        let d = await aparelho(meio)
        try await d.sendReliable(kind: THPControl.encryptedTransport, payload: [9])
        #expect(await meio.enviados.count == 2)
    }

    @Test("Sem ACK nenhum, desiste depois das tentativas")
    func desiste() async throws {
        let meio = MeioRoteirizado { _, _ in [] }
        let d = await aparelho(meio)
        await #expect(throws: ColdError.noAcknowledgement) { try await d.sendReliable(kind: THPControl.encryptedTransport, payload: [1]) }
        #expect(await meio.enviados.count == 5)
    }

    @Test("Mensagem repetida do aparelho leva ACK de novo e e descartada")
    func duplicata() async throws {
        let meio = MeioRoteirizado { _, _ in [] }
        let d = await aparelho(meio)
        let m0 = quadro(THPControl.encryptedTransport, [0xAA])
        let m1 = quadro(THPControl.encryptedTransport | THPControl.seqBit, [0xBB])
        await meio.entrega([m0, m0, m1])
        #expect(try await d.receiveReliable(timeout: .milliseconds(300)).data == [0xAA])
        #expect(try await d.receiveReliable(timeout: .milliseconds(300)).data == [0xBB])
        // Tres ACKs: 0, 0 (da repetida) e 1.
        let acks = await meio.enviados.map { $0[0] }
        #expect(acks == [THPControl.ack(for: false), THPControl.ack(for: false), THPControl.ack(for: true)])
    }

    @Test("A resposta do aparelho no lugar do ACK prova o recebimento e fica guardada")
    func ackImplicito() async throws {
        let resposta = quadro(THPControl.encryptedTransport, [0xCC])
        let meio = MeioRoteirizado { pacote, _ in THPControl.isAck(pacote[0]) ? [] : [resposta] }
        let d = await aparelho(meio)
        try await d.sendReliable(kind: THPControl.encryptedTransport, payload: [1])
        #expect(try await d.receiveReliable(timeout: .milliseconds(100)).data == [0xCC])
    }

    @Test("Erro de transporte do aparelho vira ColdError.transport; pacote de outro canal e ignorado")
    func erroDeTransporte() async throws {
        let meio = MeioRoteirizado { _, _ in
            [quadro(THPControl.ack(for: false), canal: 0x9999), quadro(THPControl.transportError, [2])]
        }
        let d = await aparelho(meio)
        await #expect(throws: ColdError.transport(.unallocatedChannel)) {
            try await d.sendReliable(kind: THPControl.encryptedTransport, payload: [1])
        }
    }

    @Test("Alocacao: so vale a resposta com o nosso nonce")
    func alocacao() async throws {
        let props = Hex.decode(Vetores.Decodifica.props)!
        let meio = MeioRoteirizado { pacote, _ in
            guard pacote[0] == THPControl.channelAllocationRequest else { return [] }
            let nonce = Array(pacote[5..<13])
            var outro = nonce
            outro[0] ^= 1
            return [quadro(THPControl.channelAllocationResponse, outro + [0x00, 0x01] + props, canal: 0xFFFF),
                    quadro(THPControl.channelAllocationResponse, nonce + [0x5A, 0x5B] + props, canal: 0xFFFF)]
        }
        let d = await aparelho(meio)
        let (canal, propriedades) = try await d.allocateChannel()
        #expect(canal == 0x5A5B && propriedades == props)
    }
}
