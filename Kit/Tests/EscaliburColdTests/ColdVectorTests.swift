#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburCold

private func hex(_ text: String) -> [UInt8] { Hex.decode(text)! }

/// Cada camada contra o trezorlib (a implementacao de referencia do host, no repositorio do firmware): os
/// vetores de Vetores.swift sairam dele, com chaves fixas.
@Suite("Carteira fria: vetores do trezorlib")
struct ColdVectorTests {
    @Test("CRC-32 igual ao zlib.crc32")
    func crc() {
        #expect(CRC32.checksum(hex(Vetores.crcEntrada)) == Vetores.crcSaida)
    }

    @Test("Pacotes de 64 e 244 bytes iguais ao Message.chunks, e a remontagem devolve a mensagem")
    func pacotes() throws {
        let frame = THPFrame(control: 0x14, channel: 0x1234, data: Array(0..<150))
        #expect(try frame.packets(packetSize: 64).map { Hex.encode($0) } == Vetores.pacotes64)
        #expect(try frame.packets(packetSize: 244).map { Hex.encode($0) } == Vetores.pacotes244)
        #expect(try THPFrame(control: 0x28, channel: 0xABCD, data: []).packets(packetSize: 64).map { Hex.encode($0) } == Vetores.ack64)

        var r = THPReassembler()
        var outcomes = Vetores.pacotes64.map { r.push(hex($0)) }
        #expect(outcomes.removeLast() == .frame(frame))
        #expect(outcomes == [.needMore, .needMore])

        // Um bit trocado no meio: o CRC recusa e nada sai.
        var corrupted = Vetores.pacotes64.map(hex)
        corrupted[1][10] ^= 0x01
        var r2 = THPReassembler()
        #expect(corrupted.map { r2.push($0) }.last == .discarded)
        // Continuacao sem pacote de inicio e descartada.
        var r3 = THPReassembler()
        #expect(r3.push(hex(Vetores.pacotes64[1])) == .discarded)
    }

    @Test("Bits do byte de controle")
    func controle() {
        #expect(THPControl.isAck(0x20) && THPControl.isAck(0x28) && !THPControl.isAck(0x24))
        #expect(THPControl.isData(0x00) && THPControl.isData(0x13) && THPControl.isData(0x1C) && !THPControl.isData(0x20))
        #expect(!THPControl.isData(0x3F) && !THPControl.isData(0x41) && !THPControl.isData(0x05))
        #expect(THPControl.kind(0x1C) == THPControl.encryptedTransport && THPControl.seq(0x1C) && THPControl.ackSeq(0x1C))
    }

    @Test("Elligator 2 igual ao curve25519.elligator2")
    func elligator() {
        for (entrada, saida) in Vetores.elligator {
            #expect(Hex.encode(Elligator2.map(hex(entrada))) == saida, "entrada \(entrada)")
        }
    }

    @Test("Corpo 2^255-19: inverso, raiz de -1 e forma canonica")
    func corpo() {
        let x = Field25519(bytes: hex(Vetores.elligator[0].entrada))
        #expect(Field25519.equal(x * x.inverted, .one))
        let i = Field25519(bytes: Field25519.hex32("b0a00e4a271beec478e42fad0618432fa7d7fb3d99004d2b0bdfc14f8024832b"))
        #expect(Field25519.equal(i * i, -Field25519.one))
        // p + 1 (nao canonico) sai 1.
        let pPlusOne = Field25519.hex32("eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f")
        #expect(Field25519(bytes: pPlusOne).bytes == Field25519.one.bytes)
    }

    @Test("CPace igual ao trezorlib (gerador, chave publica e segredo)")
    func cpace() throws {
        let hh = hex(Vetores.Cpace.hh)
        #expect(Hex.encode(CPace.generatorString(code: Array("123456".utf8), handshakeHash: hh)) == Vetores.Cpace.gen_str)
        #expect(Hex.encode(CPace.generator(code: Array("123456".utf8), handshakeHash: hh)) == Vetores.Cpace.gen)
        let r = try CPace.run(code: Array("123456".utf8), handshakeHash: hh, devicePublicKey: hex(Vetores.Cpace.b_pub),
                              privateScalar: hex(Vetores.Cpace.a_priv))
        #expect(Hex.encode(r.publicKey) == Vetores.Cpace.a_pub)
        #expect(Hex.encode(r.sharedSecret) == Vetores.Cpace.shared)
        #expect(Vetores.Cpace.shared == Vetores.Cpace.shared_b)
    }

    @Test("Codigo de 6 digitos igual ao do aparelho")
    func codigo() {
        #expect(ColdDevice.codeEntryCode(handshakeHash: hex(Vetores.Code.hh), secret: hex(Vetores.Code.secret),
                                         challenge: hex(Vetores.Code.chal)) == Vetores.Code.code)
    }

    @Test("Noise XX: as tres mensagens, o hash do handshake e as cifras iguais a biblioteca noise do trezorlib")
    func noise() throws {
        let e = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hex(Vetores.Noise.host_e))
        let s = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hex(Vetores.Noise.host_s))
        var n = NoiseXXInitiator(prologue: hex(Vetores.Noise.prologue), ephemeral: e)
        #expect(Hex.encode(try n.writeMessage1(payload: [1])) == Vetores.Noise.m1)
        #expect(try n.readMessage2(hex(Vetores.Noise.m2)).isEmpty)
        #expect(n.remoteEphemeral.map { Hex.encode($0) } == Vetores.Noise.dev_e_pub)
        #expect(n.remoteStatic.map { Hex.encode($0) } == Vetores.Noise.masked)
        let terceira = try n.writeMessage3(staticKey: s, payload: hex(Vetores.Noise.payload3))
        var cifras = terceira.ciphers
        #expect(Hex.encode(terceira.message) == Vetores.Noise.m3)
        #expect(Hex.encode(n.handshakeHash) == Vetores.Noise.hh)
        #expect(try cifras.decrypt(hex(Vetores.Noise.state)) == [0])
        #expect(try cifras.decrypt(hex(Vetores.Noise.reply)) == [0, 0, 2] + Array("resposta".utf8))
        #expect(Hex.encode(try cifras.encrypt([1, 0, 0x37] + Array("oi".utf8))) == Vetores.Noise.host_ct)
        // A mesma resposta de novo (nonce repetido) nao decifra.
        #expect(throws: ColdCrypto.Failure.authenticationFailed) { try cifras.decrypt(hex(Vetores.Noise.reply)) }
    }

    @Test("Mensagem 2 adulterada e recusada")
    func noiseAdulterado() throws {
        var n = NoiseXXInitiator(prologue: hex(Vetores.Noise.prologue),
                                 ephemeral: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hex(Vetores.Noise.host_e)))
        _ = try n.writeMessage1(payload: [1])
        var m2 = hex(Vetores.Noise.m2)
        m2[40] ^= 0x80
        #expect(throws: ColdCrypto.Failure.authenticationFailed) { try n.readMessage2(m2) }
        // Prologo diferente (propriedades trocadas por quem esta no meio) tambem.
        var outro = NoiseXXInitiator(prologue: hex(Vetores.Noise.prologue) + [0],
                                     ephemeral: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hex(Vetores.Noise.host_e)))
        _ = try outro.writeMessage1(payload: [1])
        #expect(throws: ColdCrypto.Failure.authenticationFailed) { try outro.readMessage2(hex(Vetores.Noise.m2)) }
    }

    @Test("Credencial: a chave mascarada do handshake acha o aparelho certo")
    func credencialMascarada() throws {
        let registro = ColdPairingRecord(deviceStaticPublicKey: hex(Vetores.Noise.dev_s_pub),
                                         hostStaticPrivateKey: try SecureBytes.random(count: 32), credential: [1])
        #expect(registro.matches(maskedStaticKey: hex(Vetores.Noise.masked), deviceEphemeralKey: hex(Vetores.Noise.dev_e_pub)))
        var outra = hex(Vetores.Noise.dev_e_pub)
        outra[0] ^= 1
        #expect(!registro.matches(maskedStaticKey: hex(Vetores.Noise.masked), deviceEphemeralKey: outra))
    }

    @Test("Protobuf: pedidos byte a byte iguais ao trezorlib")
    func protobufPedidos() {
        let h = DerivationPathHardened.self
        #expect(Hex.encode(ColdRequests.pairingRequest(hostName: "iPhone", appName: "Escalibur Wallet").payload) == Vetores.Codifica.pairingRequest)
        #expect(Hex.encode(ColdRequests.selectMethod(.codeEntry).payload) == Vetores.Codifica.selectMethod)
        #expect(Hex.encode(ColdRequests.codeEntryChallenge(Array(0..<16)).payload) == Vetores.Codifica.challenge)
        #expect(Hex.encode(ColdRequests.codeEntryCpaceHostTag(publicKey: Array(0..<32), tag: Array(32..<64)).payload) == Vetores.Codifica.hostTag)
        #expect(Hex.encode(ColdRequests.credentialRequest(hostStaticPublicKey: Array(0..<32), autoconnect: false, credential: nil).payload) == Vetores.Codifica.credentialRequest)
        #expect(Hex.encode(ColdRequests.endRequest.payload) == Vetores.Codifica.endRequest)
        #expect(Hex.encode(ColdRequests.createSession(passphraseOnDevice: false, deriveCardano: false).payload) == Vetores.Codifica.createSession)
        #expect(Hex.encode(ColdRequests.createSession(passphraseOnDevice: true, deriveCardano: false).payload) == Vetores.Codifica.createSessionOnDevice)
        #expect(Hex.encode(ColdRequests.getAddress(path: [h.h(84), h.h(0), h.h(0), 0, 0], coinName: "Bitcoin", show: true, scriptType: .p2wpkh).payload) == Vetores.Codifica.getAddress)
        #expect(Hex.encode(ColdRequests.getPublicKey(path: [h.h(84), h.h(0), h.h(0)], coinName: "Bitcoin", show: false, scriptType: .p2wpkh).payload) == Vetores.Codifica.getPublicKey)
        #expect(Hex.encode(ColdRequests.ethereumGetAddress(path: [h.h(44), h.h(60), h.h(0), 0, 0], show: false).payload) == Vetores.Codifica.ethGetAddress)
        #expect(Hex.encode(ColdRequests.ethereumGetPublicKey(path: [h.h(44), h.h(60), h.h(0), 0], show: false).payload) == Vetores.Codifica.ethGetPublicKey)
        #expect(Hex.encode(ColdRequests.handshakeCompletionPayload(credential: nil)) == Vetores.Codifica.completionPayloadEmpty)
        #expect(Hex.encode(ColdRequests.handshakeCompletionPayload(credential: Array("\u{0a}\u{05}hello".utf8))) == Vetores.Codifica.completionPayload)
    }

    @Test("O pedido de sessao nunca leva o campo da passphrase")
    func semPassphrase() throws {
        for onDevice in [false, true] {
            let r = try ProtoReader(ColdRequests.createSession(passphraseOnDevice: onDevice, deriveCardano: false).payload)
            #expect(r.fields[1] == nil)
        }
    }

    @Test("Protobuf: respostas do trezorlib decodificadas")
    func protobufRespostas() throws {
        let props = try ColdDeviceProperties(encoded: hex(Vetores.Decodifica.props))
        #expect(props.internalModel == "T3W1" && props.protocolVersion == (2, 1))
        #expect(props.pairingMethods == [.codeEntry, .skip, .nfc, .qrCode])

        let f = try ColdFeatures(ProtoReader(hex(Vetores.Decodifica.features)))
        #expect(f.vendor == "escaliburwallet.com" && f.version == (2, 13, 1) && f.deviceID == "ABCDEF")
        #expect(f.label == "SLIP-0014" && f.initialized && f.unlocked == true && f.model == "Escalibur")
        #expect(f.internalModel == "T3W1" && f.passphraseAlwaysOnDevice == true && f.passphraseProtection == false)

        let pk = try ColdPublicKey(ProtoReader(hex(Vetores.Decodifica.publicKey)))
        #expect(pk.depth == 3 && pk.fingerprint == 0x1234_5678 && pk.childNumber == 0x8000_0000)
        #expect(pk.chainCode == Array(0..<32) && pk.publicKey == [2] + Array(0..<32))
        #expect(pk.xpub == "xpub-teste" && pk.rootFingerprint == 0xDEAD_BEEF)

        let br = try ColdButtonRequest(ProtoReader(hex(Vetores.Decodifica.buttonRequest)))
        #expect(br.code == 10 && br.pages == 2 && br.name == "show_address")

        let failure = try ColdFailure(ProtoReader(hex(Vetores.Decodifica.failure)))
        #expect(failure.isDataError && failure.message == "Passphrase must be entered on the device")

        let cred = try ProtoReader(hex(Vetores.Decodifica.credentialResponse))
        #expect(try cred.bytes(1) == Array(0..<32) && cred.bytes(2) == Array("\u{0a}\u{05}hello".utf8))
    }

    @Test("Protobuf malformado e recusado")
    func protobufMalformado() {
        #expect(throws: ProtoReader.Failure.malformed) { try ProtoReader([0x0A, 0x05, 0x01]) }
        #expect(throws: ProtoReader.Failure.malformed) { try ProtoReader([0x08] + [UInt8](repeating: 0xFF, count: 11)) }
        #expect(throws: ProtoReader.Failure.malformed) { try ProtoReader([0x0B]) }
        #expect(throws: ProtoReader.Failure.invalidUTF8(1)) { try ProtoReader([0x0A, 0x01, 0xFF]).string(1) }
    }

    @Test("No BIP-32 com chave privada e recusado")
    func semChavePrivada() throws {
        var node = ProtoWriter()
        node.uint(1, 1); node.uint(2, 0); node.uint(3, 0); node.bytes(4, Array(0..<32)); node.bytes(5, Array(0..<32)); node.bytes(6, [2] + Array(0..<32))
        var msg = ProtoWriter()
        msg.bytes(1, node.bytes); msg.string(2, "xpub")
        #expect(throws: ColdError.self) { try ColdPublicKey(ProtoReader(msg.bytes)) }
    }

    @Test("O modulo so manda mensagens que o firmware da Escalibur responde (mensagens.lock)")
    func mensagensDoLock() throws {
        // O lock do firmware final (o de builds/final1, regravado em 28/11/2026 com a foto e o codigo do firmware no [nfc]).
        let caminho = ProcessInfo.processInfo.environment["ESCALIBUR_COLD_MENSAGENS"]
            ?? NSHomeDirectory() + "/projects/escalibur-cold/builds/final1/mensagens.lock"
        guard let texto = try? String(contentsOfFile: caminho, encoding: .utf8) else {
            // Sem o repositorio do firmware (CI): a lista embutida continua conferida pelo nome abaixo.
            #expect(ColdMessageType.sentToDevice.count == 55)
            return
        }
        let nomes = Set(texto.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.hasPrefix("#") && !$0.hasPrefix("[") })
        for (tipo, nome) in ColdMessageType.sentToDevice where !ColdMessageType.inFlowReplies.contains(tipo) {
            #expect(nomes.contains(nome), "\(nome) nao esta em mensagens.lock")
        }
        // O que vai por aproximacao tem de estar tambem na secao [nfc]: a foto da tela inicial e o codigo do firmware.
        let nfc = Self.secao("nfc", de: texto)
        for nome in ["EscaliburImagemEntregar", "GetFirmwareHash"] {
            #expect(nfc.contains(nome), "\(nome) nao esta no [nfc] de mensagens.lock")
        }
    }
}

extension ColdVectorTests {
    /// Os nomes de uma secao do mensagens.lock (`[nome]` ate a proxima secao).
    static func secao(_ nome: String, de texto: String) -> Set<String> {
        var dentro = false
        var saida: Set<String> = []
        for linha in texto.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if linha.hasPrefix("[") { dentro = linha == "[\(nome)]"; continue }
            if dentro, !linha.isEmpty, !linha.hasPrefix("#") { saida.insert(linha) }
        }
        return saida
    }
}

/// O atalho de caminho endurecido dos testes.
enum DerivationPathHardened {
    static func h(_ v: UInt32) -> UInt32 { v | 0x8000_0000 }
}
