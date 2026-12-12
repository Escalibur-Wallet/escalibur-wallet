import EscaliburCore

/// Os erros da conversa com a carteira fria.
public enum ColdError: Error, Sendable, Equatable {
    /// O aparelho respondeu com `Failure` (recusa, cancelamento na tela, dado invalido).
    case device(ColdFailure)
    /// O aparelho mandou um erro da camada de transporte (canal liberado, decifra falhou, bloqueado).
    case transport(THPTransportErrorCode)
    /// Tentativas esgotadas sem confirmacao de recebimento.
    case noAcknowledgement
    /// O aparelho mandou algo fora do protocolo (tipo inesperado, campo que nao devia vir, estado errado).
    case protocolViolation(String)
    /// O canal ainda nao foi aberto, ou ja fechou.
    case notConnected
    /// Outra operacao ainda esta em andamento neste aparelho: uma de cada vez.
    case busy
    /// O aparelho nao oferece o pareamento por codigo.
    case codeEntryUnavailable
    /// O codigo digitado nao bate com o do aparelho (ou houve alguem no meio do caminho).
    case pairingCodeMismatch
    /// O codigo precisa ter exatamente 6 digitos.
    case invalidPairingCode
    /// A rede ainda nao tem chamada para a carteira fria neste lote.
    case unsupportedChain(String)
    /// O aparelho nao reconhece este app (nunca pareou, foi apagado ou esqueceu este iPhone) e o pedido nao era parear.
    case notPaired
    /// Respondeu outra Escalibur Cold, que nao e a desta carteira.
    case wrongDevice
}

/// Quem e o app para o aparelho: o texto aparece na tela de pareamento ("Permitir {app} em {host}...") e fica
/// gravado na credencial.
public struct ColdHostIdentity: Sendable, Equatable {
    public let hostName: String
    public let appName: String

    public init(hostName: String, appName: String) {
        self.hostName = hostName
        self.appName = appName
    }
}

/// Uma credencial de reconexao: o que o app guarda (no Keychain) para abrir o canal de novo sem repetir o
/// pareamento por codigo. `hostStaticPrivateKey` e SEGREDO do app: quem tem a chave e a credencial se passa
/// pelo app diante do aparelho (ainda sujeito a confirmacao na tela, sem `autoconnect`). A credencial em si e
/// opaca, assinada pelo aparelho (HMAC com chave dele).
public struct ColdPairingRecord: Sendable {
    /// A chave estatica X25519 do aparelho (32 bytes). Identifica o aparelho entre os pareados.
    public let deviceStaticPublicKey: [UInt8]
    /// A chave estatica X25519 do app usada com este aparelho (32 bytes). Segredo.
    public let hostStaticPrivateKey: SecureBytes
    /// A credencial que o aparelho emitiu (`ThpCredentialResponse.credential`), opaca.
    public let credential: [UInt8]

    public init(deviceStaticPublicKey: [UInt8], hostStaticPrivateKey: SecureBytes, credential: [UInt8]) {
        self.deviceStaticPublicKey = deviceStaticPublicKey
        self.hostStaticPrivateKey = hostStaticPrivateKey
        self.credential = credential
    }

    /// O aparelho nao manda a chave estatica em claro no handshake: manda X25519(SHA-256(estatica || efemera),
    /// estatica). Esta e a conferencia do `find_credential` do trezorlib.
    func matches(maskedStaticKey: [UInt8], deviceEphemeralKey: [UInt8]) -> Bool {
        guard deviceStaticPublicKey.count == 32 else { return false }
        let mask = ColdCrypto.sha256(deviceStaticPublicKey + deviceEphemeralKey)
        guard let masked = try? ColdCrypto.x25519(scalar: mask, point: deviceStaticPublicKey) else { return false }
        return Hash.constantTimeEqual(masked, maskedStaticKey)
    }
}

/// Onde o app guarda as credenciais de reconexao. O modulo so define a interface: a do app e `ColdSealedCredentials` sobre o
/// Keychain (item do proprio dispositivo, sem iCloud, cifrado com uma chave que so existe com o app destravado).
public protocol ColdCredentialStore: Sendable {
    func pairingRecords() async throws -> [ColdPairingRecord]
    /// Grava por cima da credencial do mesmo aparelho: a de antes so deixa de valer com a nova gravada.
    func save(_ record: ColdPairingRecord) async throws
    /// Apaga a credencial de um aparelho. So por acao do dono (esquecer a carteira, recomecar a conexao): a recusa do
    /// aparelho (estado 0) nunca apaga.
    func remove(deviceStaticPublicKey: [UInt8]) async throws
}

/// O que acontece na tela do aparelho e precisa do usuario. O app mostra o aviso ("confirme na carteira") e,
/// no pareamento, pede o codigo de 6 digitos que o aparelho mostra.
public protocol ColdInteraction: Sendable {
    /// O aparelho esta pedindo uma confirmacao na tela dele (pareamento, conexao, endereco, passphrase).
    /// Chamado depois do `ButtonAck`; o retorno nao responde nada ao aparelho, so libera a espera.
    func deviceIsWaitingForUser(_ request: ColdButtonRequest, channel: UInt16) async

    /// O codigo de 6 digitos que o aparelho mostra, digitado pelo usuario no app.
    func pairingCode(channel: UInt16) async throws -> String

    /// O pedido ja chegou ao aparelho (com o ACK) e a resposta depende do dono na tela dele. No NFC o aparelho nao
    /// manda `ButtonRequest` (o celular esta afastado durante as telas, NFC-FORMATO 7): e por aqui que o toque acaba.
    /// Uma vez por pedido. Quando o toque cai depois de o aparelho aceitar o pedido inteiro e antes do ACK, quem fecha o
    /// toque e avisa a tela e o proprio `ColdTapTransport` (`onHandedOver`), e esta chamada nao vem.
    func deviceWillWaitForUser(_ step: ColdUserStep) async
}

/// Onde a conversa espera o dono na tela do aparelho sem `ButtonRequest`.
public enum ColdUserStep: Sendable, Equatable {
    /// Depois do `ThpPairingRequest`: PIN digitado na hora e "Conectar ao app?" (segurar).
    case approvePairing
}

public extension ColdInteraction {
    /// Pelo USB e pelo UDP o aparelho manda `ButtonRequest`, e nada mais e preciso.
    func deviceWillWaitForUser(_ step: ColdUserStep) async {}
}
