import EscaliburCore

/// O pareamento por codigo digitado (Code Entry) e a emissao da credencial de reconexao
/// (docs/common/thp/specification.md, "Pairing phase" e "Credential phase"; firmware src/apps/thp/pairing.py).
extension ColdDevice {
    func pairByCode(hostStatic: SecureBytes, maskedStaticKey: [UInt8], deviceEphemeralKey: [UInt8]) async throws -> ColdPairingRecord {
        guard properties?.pairingMethods.contains(.codeEntry) == true else { throw ColdError.codeEntryUnavailable }

        // "Permitir {app} em {host} parear com este aparelho?": ButtonRequest e confirmacao na tela.
        _ = try await call(session: 0, ColdRequests.pairingRequest(hostName: host.hostName, appName: host.appName),
                           expecting: .thpPairingRequestApproved, userStep: .approvePairing)

        // O aparelho se compromete com um segredo antes de saber o desafio do host.
        let commitmentReply = try await call(session: 0, ColdRequests.selectMethod(.codeEntry), expecting: .thpCodeEntryCommitment)
        let commitment = try commitmentReply.required(1, commitmentReply.bytes)
        guard commitment.count == 32 else { throw ColdError.protocolViolation("compromisso malformado") }

        let challenge = try ColdCrypto.randomBytes(16)
        let cpaceReply = try await call(session: 0, ColdRequests.codeEntryChallenge(challenge), expecting: .thpCodeEntryCpaceTrezor)
        let devicePublicKey = try cpaceReply.required(1, cpaceReply.bytes)
        guard devicePublicKey.count == 32 else { throw ColdError.protocolViolation("chave CPace malformada") }

        // Agora o aparelho mostra o codigo; o usuario digita no app.
        let code = try await interaction.pairingCode(channel: channel ?? 0)
        guard code.count == 6, code.allSatisfy({ $0.isASCII && $0.isNumber }) else { throw ColdError.invalidPairingCode }
        let cpace = try CPace.run(code: Array(code.utf8), handshakeHash: handshakeHash, devicePublicKey: devicePublicKey)
        let tag = ColdCrypto.sha256(cpace.sharedSecret)

        let secretReply: ProtoReader
        do {
            secretReply = try await call(session: 0, ColdRequests.codeEntryCpaceHostTag(publicKey: cpace.publicKey, tag: tag),
                                         expecting: .thpCodeEntrySecret)
        } catch ColdError.device(let failure) where failure.isDataError {
            // "Unexpected Code Entry Tag": o codigo nao era o da tela, ou alguem no meio trocou as chaves.
            throw ColdError.pairingCodeMismatch
        }
        let secret = try secretReply.required(1, secretReply.bytes)

        // O segredo revelado tem de ser o do compromisso e gerar o mesmo codigo com o nosso desafio e o nosso
        // hash do handshake: so assim o codigo da tela prova que nao ha ninguem no meio.
        guard Hash.constantTimeEqual(ColdCrypto.sha256(secret), commitment) else { throw ColdError.pairingCodeMismatch }
        guard Self.codeEntryCode(handshakeHash: handshakeHash, secret: secret, challenge: challenge) == code else {
            throw ColdError.pairingCodeMismatch
        }

        // Credencial de reconexao, sem autoconnect: a cada reconexao o aparelho pede confirmacao na tela.
        let hostStaticPublicKey = try ColdCrypto.x25519PublicKey(scalar: hostStatic)
        let credentialReply = try await call(
            session: 0,
            ColdRequests.credentialRequest(hostStaticPublicKey: hostStaticPublicKey, autoconnect: false, credential: nil),
            expecting: .thpCredentialResponse
        )
        let deviceStatic = try credentialReply.required(1, credentialReply.bytes)
        let credential = try credentialReply.required(2, credentialReply.bytes)
        let record = ColdPairingRecord(deviceStaticPublicKey: deviceStatic, hostStaticPrivateKey: hostStatic, credential: credential)
        // A chave estatica que o aparelho declara tem de ser a mesma que ele usou (mascarada) neste handshake.
        guard record.matches(maskedStaticKey: maskedStaticKey, deviceEphemeralKey: deviceEphemeralKey) else {
            throw ColdError.protocolViolation("a chave estatica da credencial nao e a do handshake")
        }
        try await credentials.save(record)
        phase = .credential
        return record
    }

    /// SHA-256(CodeEntry || hash do handshake || segredo || desafio) como inteiro big-endian, modulo 10^6,
    /// em 6 digitos com zeros a esquerda.
    static func codeEntryCode(handshakeHash: [UInt8], secret: [UInt8], challenge: [UInt8]) -> String {
        let digest = ColdCrypto.sha256([UInt8(ColdPairingMethod.codeEntry.rawValue)] + handshakeHash + secret + challenge)
        var value: UInt64 = 0
        for byte in digest { value = (value * 256 + UInt64(byte)) % 1_000_000 }
        let digits = String(value)
        return String(repeating: "0", count: 6 - digits.count) + digits
    }
}
