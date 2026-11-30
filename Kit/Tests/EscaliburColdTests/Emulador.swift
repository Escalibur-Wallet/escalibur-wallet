#if canImport(Darwin)
import Darwin
#endif
import EscaliburCold
import Foundation

/// O emulador da Escalibur Cold para os testes: o processo de tools/cold/emulador.py (sobe o emulador ja
/// compilado do repositorio do firmware numa porta so deste teste, carrega a frase de teste e aperta a tela
/// pelo debuglink) e o transporte UDP ate ele. So existe nos testes: o modulo nao tem rede.
enum EmuladorCold {
    static var firmware: String {
        ProcessInfo.processInfo.environment["ESCALIBUR_COLD_FIRMWARE"] ?? NSHomeDirectory() + "/projects/escalibur-cold/firmware"
    }
    static var ambiente: String { (firmware as NSString).deletingLastPathComponent + "/env.sh" }
    static var binario: String { firmware + "/core/build/artifacts/T3W1/firmware-emu" }
    static var porta: UInt16 { UInt16(ProcessInfo.processInfo.environment["ESCALIBUR_COLD_PORTA"] ?? "") ?? 21500 }

    /// O script ao lado do Kit, em tools/cold, achado a partir deste arquivo.
    static var script: String {
        let aqui = URL(fileURLWithPath: #filePath)
        return aqui.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tools/cold/emulador.py").path
    }

    /// Sem o binario do emulador (CI, outra maquina) ou com ESCALIBUR_COLD_EMULADOR=0, os testes ao vivo sao pulados.
    static var disponivel: Bool {
        ProcessInfo.processInfo.environment["ESCALIBUR_COLD_EMULADOR"] != "0"
            && FileManager.default.isExecutableFile(atPath: binario)
            && FileManager.default.fileExists(atPath: ambiente)
            && FileManager.default.fileExists(atPath: script)
    }
}

/// O processo auxiliar, com uma conversa por linhas.
final class ProcessoEmulador: @unchecked Sendable {
    enum Falha: Error { case naoSubiu(String), semResposta(String), resposta(String) }

    private let processo = Process()
    private let entrada = Pipe()
    private let saida = Pipe()
    private let lock = NSLock()
    private var linhas: [String] = []
    private var resto = Data()
    private let chegou = DispatchSemaphore(value: 0)
    let registro: String

    init(porta: UInt16) throws {
        registro = NSTemporaryDirectory() + "escalibur-cold-emulador-\(porta).log"
        FileManager.default.createFile(atPath: registro, contents: nil)
        processo.executableURL = URL(fileURLWithPath: "/bin/bash")
        let comando = "source \(Self.aspas(EmuladorCold.ambiente)) && exec python -I -u \(Self.aspas(EmuladorCold.script)) \(porta)"
        processo.arguments = ["-c", comando]
        var env = ProcessInfo.processInfo.environment
        env["ESCALIBUR_COLD_FIRMWARE"] = EmuladorCold.firmware
        processo.environment = env
        processo.standardInput = entrada
        processo.standardOutput = saida
        processo.standardError = FileHandle(forWritingAtPath: registro)
        saida.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let dados = handle.availableData
            guard let self, !dados.isEmpty else { return }
            self.lock.lock()
            self.resto.append(dados)
            var novas = 0
            while let fim = self.resto.firstIndex(of: 0x0A) {
                self.linhas.append(String(decoding: self.resto[self.resto.startIndex..<fim], as: UTF8.self))
                self.resto.removeSubrange(self.resto.startIndex...fim)
                novas += 1
            }
            self.lock.unlock()
            for _ in 0..<novas { self.chegou.signal() }
        }
        try processo.run()
    }

    private static func aspas(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// A proxima linha do auxiliar (bloqueia uma fila de fundo, nao o executor do Swift).
    func proximaLinha(prazo: TimeInterval) async throws -> String {
        let linha: String? = await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                guard self.chegou.wait(timeout: .now() + prazo) == .success else { return cont.resume(returning: nil) }
                self.lock.lock()
                let l = self.linhas.removeFirst()
                self.lock.unlock()
                cont.resume(returning: l)
            }
        }
        guard let linha else { throw Falha.semResposta("sem resposta em \(prazo) s; veja \(registro)") }
        return linha
    }

    /// Espera o "PRONTO" (o emulador subiu e tem a frase de teste).
    func esperaPronto() async throws {
        while true {
            let l = try await proximaLinha(prazo: 120)
            if l.hasPrefix("PRONTO") { return }
            if l.hasPrefix("ERRO") { throw Falha.naoSubiu(l) }
        }
    }

    private let fila = DispatchQueue(label: "escalibur.cold.emulador")

    /// Um comando e a resposta dele. Os comandos entram numa fila serial: uma confirmacao em andamento e um
    /// pedido de codigo nao trocam as respostas entre si.
    func comando(_ texto: String, prazo: TimeInterval = 60) async throws -> String {
        let resposta: String? = await withCheckedContinuation { cont in
            fila.async {
                self.entrada.fileHandleForWriting.write(Data((texto + "\n").utf8))
                guard self.chegou.wait(timeout: .now() + prazo) == .success else { return cont.resume(returning: nil) }
                self.lock.lock()
                let l = self.linhas.removeFirst()
                self.lock.unlock()
                cont.resume(returning: l)
            }
        }
        guard let resposta else { throw Falha.semResposta("\(texto): sem resposta em \(prazo) s; veja \(registro)") }
        if resposta.hasPrefix("ERRO") { throw Falha.resposta("\(texto): \(resposta)") }
        return resposta
    }

    /// "sair": o auxiliar desliga o emulador e o modelo do TROPIC01. Se nao sair, leva SIGTERM.
    func encerra() {
        try? entrada.fileHandleForWriting.write(contentsOf: Data("sair\n".utf8))
        try? entrada.fileHandleForWriting.close()
        let limite = Date().addingTimeInterval(20)
        while processo.isRunning && Date() < limite { usleep(100_000) }
        if processo.isRunning { processo.terminate() }
        saida.fileHandleForReading.readabilityHandler = nil
    }
}

/// UDP ate o emulador, pacotes de 64 bytes, como o `UdpTransport` do trezorlib.
final class TransporteUDP: ColdTransport, @unchecked Sendable {
    let packetSize = 64
    private let fd: Int32

    init(porta: UInt16) throws {
        fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw ColdTransportError.disconnected }
        var endereco = sockaddr_in()
        endereco.sin_family = sa_family_t(AF_INET)
        endereco.sin_port = porta.bigEndian
        endereco.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &endereco) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0 else { close(fd); throw ColdTransportError.disconnected }
    }

    deinit { close(fd) }

    func send(_ packet: [UInt8]) async throws {
        guard packet.count == packetSize else { throw ColdTransportError.wrongPacketSize }
        let n = packet.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
        guard n == packet.count else { throw ColdTransportError.disconnected }
    }

    func receive(timeout: Duration) async throws -> [UInt8] {
        let ms = Int32(clamping: timeout.components.seconds * 1000 + timeout.components.attoseconds / 1_000_000_000_000_000)
        let fd = self.fd
        let pacote: [UInt8]? = await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&p, 1, max(ms, 1)) == 1 else { return cont.resume(returning: nil) }
                var buffer = [UInt8](repeating: 0, count: 2048)
                let n = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
                cont.resume(returning: n > 0 ? Array(buffer.prefix(n)) : [])
            }
        }
        guard let pacote else { throw ColdTransportError.timeout }
        guard !pacote.isEmpty else { throw ColdTransportError.disconnected }
        return pacote
    }
}

/// Credenciais em memoria (no app, o Keychain).
actor CredenciaisEmMemoria: ColdCredentialStore {
    private var registros: [ColdPairingRecord] = []
    private(set) var gravacoes = 0

    func pairingRecords() async throws -> [ColdPairingRecord] { registros }

    func save(_ record: ColdPairingRecord) async throws {
        registros.removeAll { $0.deviceStaticPublicKey == record.deviceStaticPublicKey }
        registros.append(record)
        gravacoes += 1
    }

    func remove(deviceStaticPublicKey: [UInt8]) async throws {
        registros.removeAll { $0.deviceStaticPublicKey == deviceStaticPublicKey }
    }
}

/// Quem esta na frente do aparelho: o auxiliar confirma cada tela e le o codigo do pareamento.
struct InteracaoEmulador: ColdInteraction {
    let emulador: ProcessoEmulador
    let diario: Diario
    var errarCodigo = false

    actor Diario {
        private(set) var telas: [ColdButtonRequest] = []
        private(set) var erros: [String] = []
        func tela(_ r: ColdButtonRequest) { telas.append(r) }
        func erro(_ e: String) { erros.append(e) }
    }

    /// Como o app: avisa e volta na hora; quem aperta a tela trabalha em paralelo, enquanto o aparelho espera.
    func deviceIsWaitingForUser(_ request: ColdButtonRequest, channel: UInt16) async {
        await diario.tela(request)
        let emulador = self.emulador, diario = self.diario
        Task {
            do {
                _ = try await emulador.comando("confirma \(request.pages.map(String.init) ?? "-")")
            } catch {
                await diario.erro("\(error)")
            }
        }
    }

    func pairingCode(channel: UInt16) async throws -> String {
        let resposta = try await emulador.comando("codigo \(String(format: "%04x", channel))")
        let codigo = String(resposta.dropFirst("CODIGO ".count))
        guard errarCodigo else { return codigo }
        return String(format: "%06d", (Int(codigo)! + 1) % 1_000_000)
    }
}
