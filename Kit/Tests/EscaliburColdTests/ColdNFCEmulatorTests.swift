#if canImport(Darwin)
import Darwin
#endif
import EscaliburChains
import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburCold

/// A ponte de teste do NFC no emulador (NFC-FORMATO 8): o mesmo cartao do aparelho numa porta UDP (`porta + 7`), com
/// datagramas `tipo (1) | seq (2) | conteudo`. 01 CAMPO_LIGOU -> 81 + UID; 02 CAMPO_CAIU; 03 APDU -> 83 + R-APDU.
/// Silencio e "nao ha cartao" (tela fechada) ou "etiqueta perdida". Os APDUs sao byte a byte os do Core NFC do app.
final class PonteNFC: ColdAPDUChannel, @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var seq: UInt16 = 0
    /// Quanto esperar cada resposta. No emulador o cartao so responde com o Python livre (a derivacao da seed atrasa).
    let prazo: TimeInterval

    init(porta: UInt16, prazo: TimeInterval = 5) throws {
        self.prazo = prazo
        fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw ColdNFCError.unavailable }
        var endereco = sockaddr_in()
        endereco.sin_family = sa_family_t(AF_INET)
        endereco.sin_port = porta.bigEndian
        endereco.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &endereco) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0 else { close(fd); throw ColdNFCError.unavailable }
    }

    deinit { close(fd) }

    private func proximo() -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        seq &+= 1
        return seq
    }

    /// Um datagrama e a resposta com o mesmo seq (respostas de seq antigo sao descartadas, como no aparelho).
    private func troca(_ tipo: UInt8, _ conteudo: [UInt8], espera: UInt8?, prazo: TimeInterval) async -> [UInt8]? {
        let n = proximo()
        let datagrama = [tipo, UInt8(n >> 8), UInt8(n & 0xFF)] + conteudo
        let fd = self.fd
        return await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                _ = datagrama.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
                guard let espera else { return cont.resume(returning: []) }
                let limite = Date().addingTimeInterval(prazo)
                while true {
                    let ms = Int32(max(1, limite.timeIntervalSinceNow * 1000))
                    var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    guard limite.timeIntervalSinceNow > 0, poll(&p, 1, ms) == 1 else { return cont.resume(returning: nil) }
                    var buffer = [UInt8](repeating: 0, count: 1024)
                    let lido = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
                    guard lido >= 3, buffer[0] == espera, UInt16(buffer[1]) << 8 | UInt16(buffer[2]) == n else { continue }
                    return cont.resume(returning: Array(buffer[3..<lido]))
                }
            }
        }
    }

    /// O iPhone chega perto: o cartao existe (tela de encostar aberta) e devolve o UID sorteado.
    func campoLigou() async throws -> [UInt8] {
        guard let uid = await troca(0x01, [], espera: 0x81, prazo: 1) else { throw ColdNFCError.noResponse }
        return uid
    }

    func campoCaiu() async { _ = await troca(0x02, [], espera: nil, prazo: 0) }

    func transmit(_ command: [UInt8]) async throws -> [UInt8] {
        guard let resposta = await troca(0x03, command, espera: 0x83, prazo: prazo) else { throw ColdNFCError.movedAway }
        return resposta
    }
}

extension EmuladorCold {
    /// A ponte do NFC so existe depois do lote 6 do firmware (NFC-FORMATO 8). Ligue com ESCALIBUR_COLD_PONTE_NFC=1 quando o
    /// emulador compilado tiver a ponte e o `tools/cold/emulador.py` tiver os comandos da tela de encostar.
    static var ponteNFC: Bool { disponivel && ProcessInfo.processInfo.environment["ESCALIBUR_COLD_PONTE_NFC"] == "1" }
}

/// O "dono" de teste: encosta (liga o campo da ponte e entrega ao transporte) quando a conversa pede, aperta a tela do
/// emulador entre os toques e le o codigo. Como o app: cada toque e um CAMPO_LIGOU novo.
actor DonoDeTeste {
    let emulador: ProcessoEmulador
    let porta: UInt16
    private(set) var toques = 0
    private(set) var etapas: [ColdTapStage] = []
    private var codigo: String?

    init(emulador: ProcessoEmulador, porta: UInt16) {
        self.emulador = emulador
        self.porta = porta
    }

    /// O iPhone sai de perto: o campo cai (a tela de encostar do aparelho fecha e, com um pedido completo, abre a revisao).
    func afasta() async {
        if let ponte = try? PonteNFC(porta: porta + 7) { await ponte.campoCaiu() }
    }

    /// Um toque: campo novo na ponte, e o canal para o transporte.
    func encosta(_ transporte: ColdTapTransport) async throws {
        let ponte = try PonteNFC(porta: porta + 7, prazo: 15)
        _ = try await ponte.campoLigou()
        toques += 1
        try await transporte.attach(ponte)
    }

    /// O que a tela do app mostraria, e o que o dono faria no aparelho.
    func etapa(_ etapa: ColdTapStage, flow: ColdTapFlow) async {
        etapas.append(etapa)
        do {
            switch etapa {
            case .tap:
                try await encosta(flow.transport)
            case .confirmOnDevice:
                _ = try await emulador.comando("pin-e-conectar", prazo: 60)
                try await encosta(flow.transport)
            case .enterCode:
                let resposta = try await emulador.comando("codigo-nfc", prazo: 30)
                await flow.provideCode(String(resposta.dropFirst("CODIGO ".count)))
            case .allowOnDevice:
                _ = try await emulador.comando("permite", prazo: 30)
                try await encosta(flow.transport)
            case .interrupted:
                try await encosta(flow.transport)
            }
        } catch {
            Issue.record("o dono de teste nao conseguiu: \(error)")
        }
    }
}

/// De ponta a ponta pelo NFC do emulador: os mesmos APDUs do iPhone, pela ponte UDP. Depende da ponte do firmware (lote 6)
/// e dos comandos `abre-nfc`, `pin-e-conectar`, `codigo-nfc` e `permite` no `tools/cold/emulador.py`; ate la, pulado.
@Suite("Carteira fria: pareamento e chaves pelo NFC do emulador", .serialized)
struct ColdNFCEmulatorTests {
    @Test("Parear em 3 toques (codigo depois do toque 2) e ler as chaves em 1 toque, iguais as da carteira quente",
          .enabled(if: EmuladorCold.ponteNFC, "ponte NFC do emulador ainda nao existe (NFC-FORMATO 8; ESCALIBUR_COLD_PONTE_NFC=1)"),
          .timeLimit(.minutes(20)))
    func pairAndRead() async throws {
        let porta = EmuladorCold.porta
        let emulador = try ProcessoEmulador(porta: porta)
        defer { emulador.encerra() }
        try await emulador.esperaPronto()
        let credenciais = CredenciaisEmMemoria()
        let dono = DonoDeTeste(emulador: emulador, porta: porta)
        let app = ColdHostIdentity(hostName: "iPhone", appName: "Escalibur Wallet")

        // Sem a tela de encostar aberta, o cartao nao existe: silencio.
        await #expect(throws: ColdNFCError.noResponse) { _ = try await PonteNFC(porta: porta + 7).campoLigou() }

        _ = try await emulador.comando("abre-nfc")
        let holder = FlowHolder()
        let pareamento = ColdTapFlow(purpose: .pairing, pollInterval: .milliseconds(5)) { etapa in
            if let flow = await holder.flow { await dono.etapa(etapa, flow: flow) }
        }
        await holder.set(pareamento)
        let conexao = try await pareamento.pair(credentials: credenciais, host: app)
        #expect(!conexao.reconnected)
        #expect(await dono.toques == 3)
        #expect(try await credenciais.pairingRecords().count == 1)
        let registros = await pareamento.records()
        #expect(registros.map(\.step) == [1, 2, 3])
        #expect(registros.allSatisfy { $0.passedAllChecks && $0.outcome == .completed })
        print("pareamento: \(registros.map { "toque \($0.step): \($0.counters.apdus) APDUs, \($0.counters.apduBytesToDevice)/\($0.counters.apduBytesFromDevice) B" })")

        // No fim do pareamento o aparelho diz "Phone connected" e pede a licenca de leitura: o dono permite, e abre de novo
        // a tela de encostar para a leitura.
        _ = try await emulador.comando("permite", prazo: 30)
        _ = try await emulador.comando("abre-nfc", prazo: 30)

        // Ler as chaves: um toque, com a credencial, sem "Conectar?" (a licenca foi dada no fim do pareamento).
        guard let aparelho = conexao.deviceStaticPublicKey else { Issue.record("sem a chave do aparelho"); return }
        let leitura = ColdTapFlow(purpose: .readAccounts, pollInterval: .milliseconds(5)) { etapa in
            if let flow = await holder.flow { await dono.etapa(etapa, flow: flow) }
        }
        await holder.set(leitura)
        let contas = try await leitura.readAccounts(credentials: credenciais, host: app, expectedDevice: aparelho)
        await dono.afasta()
        // Todas as redes que o app mostra, pelo toque, iguais as da carteira quente da mesma frase (NFC-FORMATO 7.2).
        let quente = try AccountDeriver.derive(try ColdOrderEmulatorTests.segredo(), chains: ColdDevice.readableChains).accounts
        #expect(contas.missing.isEmpty, "faltaram: \(contas.missing)")
        for chain in ColdDevice.readableChains {
            let a = contas.accounts.first { $0.chainID == chain.id }, b = quente.first { $0.chainID == chain.id }
            #expect(a != nil && a?.address == b?.address, "\(chain.id): aparelho \(a?.address ?? "-") | quente \(b?.address ?? "-")")
            #expect(a?.publicKey == b?.publicKey, "\(chain.id): chave publica")
        }
        // A versao da Escalibur (Features campo 200) e o numero da base, no mesmo toque.
        #expect(contas.firmware == "0.1.0" && contas.firmwareBase == "2.13.1", "\(contas.firmware ?? "-") / \(contas.firmwareBase ?? "-")")
        #expect(await leitura.records().allSatisfy(\.passedAllChecks))
        print("leitura pelo NFC: \(contas.accounts.count) contas, faltaram \(contas.missing), firmware \(contas.firmware ?? "-")")
        print("toques da leitura: \(await leitura.records().map { "\($0.counters.apdus) APDUs, \($0.duration) s" })")

        // Enviar pelo NFC com a volta por QR: Bitcoin (pelo planejador do app) e EVM. Entrega no toque 1 com a chave_volta,
        // revisao e deslizar no aparelho, os QR cifrados lidos pelo trace da debuglink (`qr-volta` do auxiliar), conferencia
        // do app. Nada vai para a rede.
        let btc = try #require(contas.accounts.first { $0.chainID == Chain.bitcoin.id })
        let planoBTC = try ColdOrderEmulatorTests.planoBitcoin(btc)
        let eth = try #require(contas.accounts.first { $0.chainID == Chain.ethereum.id })
        let conta = try EVMAccount(path: eth.path, publicKey: eth.publicKey)
        let para = try EVMAddress("0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed")
        let txEVM = try EVMTransaction(chain: .ethereum, account: conta, nonce: 2, fee: .eip1559(maxPriorityFeePerGas: 1_000_000_000, maxFeePerGas: 30_000_000_000),
                                       gasLimit: 21_000, to: para, value: BigUInt(12_300_000_000_000_000), data: [])
        let pedidoEVM = try ColdEVMOrder.build(txEVM, display: ColdOrderDisplay(amount: txEVM.value, assetID: "ethereum", destination: para.checksummed,
                                                                                fee: txEVM.maxExecutionCost))
        let sol = try #require(contas.accounts.first { $0.chainID == Chain.solana.id })
        let de = try SolanaPublicKey(bytes: sol.publicKey)
        let mensagem = try SolanaMessage.compileLegacy(
            payer: de, instructions: [SolanaSystemInstruction.transfer(from: de, to: try SolanaPublicKey(bytes: [UInt8](repeating: 0x22, count: 32)),
                                                                      lamports: 10_000_000)],
            recentBlockhash: try SolanaBlockhash(bytes: [UInt8](repeating: 0x33, count: 32)))
        let txSol = try SolanaTransaction(message: mensagem, signerPath: sol.path, signer: de, lastValidBlockHeight: 1)
        let pedidoSol = try ColdSolanaOrder.build(txSol, display: ColdOrderDisplay(amount: 10_000_000, assetID: "solana", destination: "", fee: 0))
        let casos: [(String, ColdOrder, any SignableTransaction)] = [
            ("Bitcoin", try ColdOrderBuilder.build(planoBTC)[0], planoBTC.transactions[0]),
            ("EVM", pedidoEVM, txEVM),
            ("Solana", pedidoSol, txSol),
        ] + (try ColdOrderEmulatorTests.casosLedger(contas.accounts))
        for (nome, pedido, tx) in casos {
            _ = try await emulador.comando("abre-nfc", prazo: 30)
            let entrega = ColdTapFlow(purpose: .signDeliver, pollInterval: .milliseconds(5)) { etapa in
                if let flow = await holder.flow { await dono.etapa(etapa, flow: flow) }
            }
            await holder.set(entrega)
            var volta = ColdQRReturn(orderID: ColdOrderWire.orderID(try ColdOrderWire.package(pedido)))
            let estado = try await entrega.deliver(pedido, resume: false, returnKey: volta.publicKey, credentials: credenciais, host: app,
                                                   expectedDevice: aparelho)
            #expect(estado == .complete, "\(nome): \(estado)")
            await dono.afasta()
            let revisao = try await emulador.comando("assina Signed", prazo: 150)
            let resultado = try await ColdOrderEmulatorTests.lerVolta(&volta, emulador: emulador)
            guard case .signed(let mensagens) = resultado else { Issue.record("\(nome): sem assinatura: \(resultado)"); continue }
            let assinada = try ColdOrderCheck.signedTransaction(tx, order: pedido, result: mensagens)
            // ECDSA (RFC 6979) e deterministico: tem de ser a assinatura da chave da frase. O Ed25519 do Kit (CryptoKit) nao e
            // deterministico: la vale a conferencia do app (assinatura valida da chave guardada sobre a mensagem do app).
            if !(tx is SolanaTransaction) && !(tx is StellarTransaction) {
                let local = try ColdOrderEmulatorTests.assinaturaLocal(tx)
                #expect(assinada.raw == local.raw, "\(nome): nao e a assinatura da frase")
            }
            let registros = await entrega.records()
            let falhas = registros.flatMap(\.checks).filter { !$0.passed }
            #expect(falhas.isEmpty, "\(nome): \(falhas)")
            print("\(nome) pelo NFC: \(assinada.id), revisao \(revisao), toques \(registros.map { "\($0.purpose.rawValue) \($0.counters.apdus) APDUs \($0.counters.apduBytesToDevice)/\($0.counters.apduBytesFromDevice) B" })")
        }

        // Outro app, sem credencial, tentando ler: o aparelho nao o conhece, e nada e lido.
        let estranho = ColdTapFlow(purpose: .readAccounts, pollInterval: .milliseconds(5)) { etapa in
            if let flow = await holder.flow { await dono.etapa(etapa, flow: flow) }
        }
        await holder.set(estranho)
        _ = try await emulador.comando("abre-nfc", prazo: 60)
        await #expect(throws: ColdError.self) {
            _ = try await estranho.readAccounts(credentials: CredenciaisEmMemoria(), host: app, expectedDevice: aparelho)
        }
    }
}

actor FlowHolder {
    private(set) var flow: ColdTapFlow?
    func set(_ flow: ColdTapFlow) { self.flow = flow }
}
