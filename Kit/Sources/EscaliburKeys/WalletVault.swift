#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import EscaliburCore
import Foundation

/// O segredo de uma carteira: a entropia BIP-39, o idioma e a 25a palavra.
///
/// Guarda-se a entropia (16 a 32 bytes), nao as palavras: e o menor segredo que
/// reconstroi a frase e a seed, e o registro fica do mesmo tamanho para qualquer
/// carteira. A 25a palavra nunca e guardada (pedido do dono, 05/11/2026): ela so existe
/// aqui durante uma operacao, digitada pelo dono (`PassphraseProof`).
public struct WalletSecret: Sendable {
    public let entropy: SecureBytes
    public let language: BIP39Language
    public let passphrase: SecureBytes

    public init(entropy: SecureBytes, language: BIP39Language, passphrase: SecureBytes) {
        self.entropy = entropy
        self.language = language
        self.passphrase = passphrase
    }

    /// A partir de uma frase ja canonica e validada. A 25a palavra entra numa copia propria, ja em
    /// NFKD: a seed de hoje e a de qualquer outra carteira BIP-39 sao a mesma, e derivar nunca precisa
    /// normalizar de novo. A de quem chama sai zerada: o segredo nunca divide o buffer com quem chama,
    /// e zera-lo depois nao muda a carteira (revisao de blockchain de 05/11/2026: no Android, o buffer
    /// ASCII era o mesmo, e o zerar de depois gravava a carteira de base).
    public static func from(phrase: SecureBytes, language: BIP39Language, passphrase: SecureBytes? = nil) throws -> WalletSecret {
        let entropy = try BIP39.entropy(fromPhrase: phrase, language: language)
        let stored = passphrase.map(BIP39.nfkd) ?? SecureBytes(capacity: 1)
        passphrase?.wipe()
        return WalletSecret(entropy: entropy, language: language, passphrase: stored)
    }

    /// A passphrase de um envelope de antes: a que uma versao anterior gravou fora de NFKD (com acento
    /// composto) deu a conta da Cardano pelos bytes como estao, e a carteira importada tem de dar a mesma.
    /// Devolve o segredo com esses bytes (a raiz e as outras redes normalizam sozinhas) e se era o caso;
    /// fora dele, o `from` de sempre, em NFKD. A passphrase entra numa copia propria, e a de quem chama sai zerada.
    public static func fromEnvelope(phrase: SecureBytes, language: BIP39Language, passphrase: SecureBytes) throws -> (secret: WalletSecret, legacy: Bool) {
        let normalized = BIP39.nfkd(passphrase)
        let legacy = passphrase.count > 0 && !Hash.constantTimeEqual(normalized, passphrase)
        normalized.wipe()
        guard legacy else { return (try from(phrase: phrase, language: language, passphrase: passphrase), false) }
        let entropy = try BIP39.entropy(fromPhrase: phrase, language: language)
        // Uma copia propria, como no `from`: a de quem chama sai zerada.
        let own = SecureBytes(capacity: passphrase.count)
        passphrase.withUnsafeBytes { own.append(contentsOf: $0.bindMemory(to: UInt8.self)) }
        passphrase.wipe()
        return (WalletSecret(entropy: entropy, language: language, passphrase: own), true)
    }

    public func phrase() throws -> SecureBytes {
        try BIP39.phrase(fromEntropy: entropy, language: language)
    }

    /// A seed de 64 bytes. A 25a palavra entra aqui, sempre.
    public func seed() throws -> SecureBytes {
        let words = try phrase()
        defer { words.wipe() }
        return try BIP39.seed(phrase: words, passphrase: passphrase)
    }

    public func wipe() {
        entropy.wipe()
        passphrase.wipe()
    }
}

/// Um cofre por carteira: DEK propria, embrulhada por uma chave derivada da RK.
///
/// ```
/// RK ─HKDF(salt_w, "…/v1/dek" ‖ id)─► KEK_w ─► DEK_w ─HKDF(salt_s, "…/v1/seed")─► registro
/// ```
///
/// Com uma DEK por carteira: trocar o PIN nao toca nenhum registro, apagar uma
/// carteira destroi so a dela, e uma camada extra numa carteira (carteira-cofre) nao
/// muda as outras. Cada gravacao sorteia salts novos, entao a chave de cada cifra
/// nunca se repete e o nonce fixo em zero e seguro, como no formato do Escalibur.
public final class WalletVault: @unchecked Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case notFound
        case corrupted
        /// A RK de antes de uma troca em andamento (`RootKeyVault`, o diario `rk.giro`): o registro nao e gravado com ela. Uma
        /// operacao que abriu a RK antes da troca e grava depois perderia a carteira quando a troca terminasse (revisao de
        /// 07/12/2026). Abrir de novo da a nova.
        case stale
    }

    static let version: UInt8 = 1
    static let recordLength = 320
    /// O registro cifrado inteiro: versao (1), salt da carteira (32), DEK embrulhada com a tag (48), salt da seed (32), o
    /// registro (320) e a tag dele (16). 449 bytes, para qualquer carteira.
    public static let blobLength = 1 + 32 + 48 + 32 + recordLength + 16
    /// O tamanho maximo da passphrase digitada, depois do NFKD. Nao e mais um limite do registro
    /// (ela nao e gravada), e continua o mesmo para quem ja tem uma.
    public static let maxPassphraseBytes = 256

    let store: any SecretStore
    /// Uma gravacao por vez: gravar, apagar, a limpeza da passphrase, o apagar da varredura e a troca da RK (`reencrypt`) nunca
    /// se cruzam no mesmo registro (revisao de 07/12/2026). Nunca chama o cofre da RK com ela presa.
    private let lock = NSLock()

    public init(store: any SecretStore) {
        self.store = store
    }

    /// A conta do registro de uma carteira no armazenamento. Publica para a varredura dos arquivos do Android, que calcula o
    /// nome do arquivo de cada carteira da lista (`AndroidVaultFiles`).
    public static func account(_ id: UUID) -> String { "seed.\(id.uuidString.lowercased())" }

    public func exists(_ id: UUID) -> Bool { store.exists(Self.account(id)) }

    /// Existe, nao existe, ou o chaveiro nao conseguiu dizer.
    public func probe(_ id: UUID) -> ItemState { store.probe(Self.account(id)) }

    public func delete(_ id: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        try store.delete(Self.account(id))
    }

    /// O diario da troca da RK parada no teto cuja RK de antes o cofre entregou as operacoes (`holdJournalRoot`). Sob `lock`.
    private var heldJournal: [UInt8]?

    /// Chamado pelo `RootKeyVault`, sob a trava dele (a ordem das travas e sempre a dele, depois esta):
    /// - com o diario, quando a troca esta no teto, nenhum registro saiu da RK de antes (sem o passo `records`) e o cofre
    ///   entregou a RK de antes a quem pediu: so entao um registro NOVO pode ser gravado com ela (`save`);
    /// - com nil, antes de qualquer passagem dos dados comecar: dali em diante so a RK nova grava, como sempre.
    /// So em memoria: o processo que nasce de novo recusa ate o cofre entregar a RK de antes outra vez.
    func holdJournalRoot(_ journal: RotationJournal?) {
        lock.lock(); defer { lock.unlock() }
        heldJournal = journal?.check
    }

    /// Com uma troca da RK em andamento, so a RK nova grava (`Failure.stale`). O chaveiro que nao responde, ou o diario que nao
    /// se le: recusa tambem. Sob `lock`.
    ///
    /// `admitsHeld` (so o `save`; revisao de 08/12/2026): a RK de antes tambem grava, enquanto a troca esta parada no teto sem
    /// ter tocado em nada. No teto o cofre entrega a RK de antes as operacoes, e criar ou importar carteira falhava aqui. As
    /// quatro condicoes, todas: o `RootKeyVault` marcou este mesmo diario (`holdJournalRoot`: no teto, sem passagem rodando);
    /// o diario gravado nao tem o passo `records` nem o `data` (nenhum registro saiu da RK de antes); e `rk` e a RK que abre o
    /// diario. Nao reabre o furo de 07/12 (a sessao de antes gravando depois de a troca andar): a marca sai, sob esta mesma
    /// trava, antes de qualquer passagem comecar, e a passagem lista os registros depois disso (no iPhone, pelo chaveiro; no
    /// Android, pelos metadados). Fora do teto, e para a limpeza da passphrase e a varredura, nada muda: so a nova.
    private func refuseStaleLocked(_ rk: SecureBytes, admitsHeld: Bool = false) throws {
        switch store.probe(RootKeyVault.Account.rotationJournal) {
        case .absent: return
        case .unknown: throw Failure.stale
        case .present:
            guard let data = try? store.read(RootKeyVault.Account.rotationJournal, context: nil), let journal = RotationJournal(data) else {
                throw Failure.stale
            }
            if journal.isNew(rk) { return }
            guard admitsHeld, let heldJournal, Hash.constantTimeEqual(heldJournal, journal.check),
                  journal.steps.isDisjoint(with: [.records, .data]), let opened = journal.open(with: rk) else { throw Failure.stale }
            opened.wipe()
        }
    }

    // MARK: Gravar

    /// Grava a entropia e o idioma. A passphrase do `secret` nunca entra no registro (pedido do
    /// dono, 05/11/2026): o tamanho dela vai zero, e o lugar dela, preenchido com zeros como o resto.
    public func save(_ secret: WalletSecret, walletID: UUID, rk: SecureBytes) throws {
        lock.lock(); defer { lock.unlock() }
        try refuseStaleLocked(rk, admitsHeld: true)
        let blob = try sealedBlob(secret, walletID: walletID, rk: rk)
        let account = Self.account(walletID)
        if store.exists(account) {
            // O registro que ja existe e esta RK nao abre (uma RK de antes de uma troca que ja terminou): nunca por cima.
            if let before = try store.read(account, context: nil), case .refused = Self.unseal(before, walletID: walletID, rk: rk) {
                throw Failure.stale
            }
            try store.update(blob, account: account)
        } else {
            try store.add(blob, account: account, protection: .standard, context: nil)
        }
    }

    /// O registro cifrado, sem gravar.
    private func sealedBlob(_ secret: WalletSecret, walletID: UUID, rk: SecureBytes) throws -> Data {
        let record = SecureBytes(capacity: Self.recordLength)
        record.append(Self.version)
        record.append(secret.language.storageCode)
        record.append(UInt8(secret.entropy.count))
        secret.entropy.withUnsafeBytes { record.append(contentsOf: $0.bindMemory(to: UInt8.self)) }
        UInt16(0).bigEndianByteArray.withUnsafeBufferPointer { record.append(contentsOf: $0) }
        // Tamanho fixo: o registro nao conta quantas palavras a carteira tem.
        while record.count < Self.recordLength { record.append(0) }
        defer { record.wipe() }
        return try sealRecord(record, walletID: walletID, rk: rk)
    }

    /// O registro de 320 bytes ja montado, cifrado com sais e DEK novos.
    private func sealRecord(_ record: SecureBytes, walletID: UUID, rk: SecureBytes) throws -> Data {
        let walletSalt = try Self.randomBytes(32)
        let seedSalt = try Self.randomBytes(32)
        let dek = try SecureBytes.random(count: 32)
        defer { dek.wipe() }

        let kek = Self.kek(rk: rk, salt: walletSalt, walletID: walletID)
        let wrapped = try dek.withUnsafeData {
            try ChaChaPoly.seal($0, using: kek, nonce: Self.zeroNonce, authenticating: Self.aad(walletID, type: 0x01))
        }
        let seedKey = Self.seedKey(dek: dek, salt: seedSalt)
        let sealed = try record.withUnsafeData {
            try ChaChaPoly.seal($0, using: seedKey, nonce: Self.zeroNonce, authenticating: Self.aad(walletID, type: 0x02))
        }

        var blob = Data([Self.version])
        blob += walletSalt
        blob += wrapped.ciphertext + wrapped.tag
        blob += seedSalt
        blob += sealed.ciphertext + sealed.tag
        return blob
    }

    // MARK: Abrir

    /// Abre o registro. Chamar so dentro de uma operacao que zera tudo no fim
    /// (assinar, revelar, exportar): nada daqui fica em memoria entre operacoes.
    ///
    /// A passphrase vem sempre vazia. A que uma versao anterior gravou nao sai do registro aberto,
    /// que e zerado aqui; `purgePassphrase` a tira do cofre.
    public func open(walletID: UUID, rk: SecureBytes) throws -> WalletSecret {
        try openRecord(walletID: walletID, rk: rk, includeOld: false).secret
    }

    /// A passphrase que uma versao anterior gravou neste registro.
    public enum StoredPassphrase: Sendable, Equatable {
        case none
        /// `legacy`: gravada fora de NFKD (com acento composto), e entao a conta da Cardano dela saiu
        /// dos bytes digitados e muda se a carteira for restaurada pelas palavras. `verified`: ela, em
        /// NFKD como a digitada vai entrar, da a raiz da criacao (`fingerprint`); sem isso, a digitada
        /// tambem nao assinaria nesta versao. Sao os unicos fatos sobre ela que podem sobrar, como
        /// marcas nos metadados, antes de ela sair.
        case present(legacy: Bool, verified: Bool)
    }

    /// Ha passphrase de uma versao anterior no registro? So os fatos: ela nao sai daqui.
    public func storedPassphrase(walletID: UUID, rk: SecureBytes, fingerprint: [UInt8]? = nil) throws -> StoredPassphrase {
        let opened = try openRecord(walletID: walletID, rk: rk, includeOld: true)
        defer { opened.secret.wipe(); opened.old?.wipe() }
        guard let old = opened.old, let legacy = opened.legacy else { return .none }
        let entropy = SecureBytes(capacity: opened.secret.entropy.count)
        opened.secret.entropy.withUnsafeBytes { entropy.append(contentsOf: $0.bindMemory(to: UInt8.self)) }
        let probe = WalletSecret(entropy: entropy, language: opened.secret.language, passphrase: BIP39.nfkd(old))
        defer { probe.wipe() }
        // Duas contas: um defeito passageiro do aparelho nao vira a marca permanente de que ela nao confere, ja que a antiga
        // sai logo depois e nao ha como conferir de novo (revisao de blockchain de 05/11/2026).
        let verified = try PassphraseProof.verify(probe, fingerprint: fingerprint, cardanoPublicKey: nil) == .match
            || PassphraseProof.verify(probe, fingerprint: fingerprint, cardanoPublicKey: nil) == .match
        return .present(legacy: legacy, verified: verified)
    }

    /// A passphrase que uma versao anterior gravou sai do cofre, sempre (pedido do dono, 05/11/2026: em
    /// hipotese alguma ela fica). Nada no app a le mais: `open` a descarta, e o assinador so usa a
    /// digitada. O registro novo, com salts e DEK novos e sem ela, e aberto em memoria antes de valer, e
    /// lido de volta depois; se nao bate, o de antes volta. Devolve se havia uma. O chaveiro troca o item
    /// de uma vez (antigo ou novo, nunca metade). Vale tambem para um registro sem carteira na lista: a
    /// entropia fica (pode ser a unica copia), so a passphrase sai.
    @discardableResult
    public func purgePassphrase(walletID: UUID, rk: SecureBytes) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        let account = Self.account(walletID)
        guard let before = try store.read(account, context: nil) else { throw Failure.notFound }
        let opened = try openBlob(before, walletID: walletID, rk: rk, includeOld: true)
        defer { opened.secret.wipe(); opened.old?.wipe() }
        guard opened.old != nil else { return false }
        // Com a troca da RK em andamento, so a nova regrava (o registro regravado com a de antes ficaria nela depois da troca).
        try refuseStaleLocked(rk)
        // A sobra fisica do registro de antes (a pagina velha do chaveiro, o bloco velho do arquivo) ainda leva a passphrase,
        // cifrada sob a RK de hoje: a marca pede a troca da RK no proximo PIN (`RootKeyVault.requestKeyRotation`). Sem a marca
        // gravada, a passphrase fica para o proximo destravar, nunca sai sem ela.
        try RootKeyVault.requestKeyRotation(in: store)
        let after = try sealedBlob(opened.secret, walletID: walletID, rk: rk)
        let check = try openBlob(after, walletID: walletID, rk: rk, includeOld: true)
        defer { check.secret.wipe(); check.old?.wipe() }
        guard check.old == nil, check.secret.language == opened.secret.language,
              Hash.constantTimeEqual(check.secret.entropy, opened.secret.entropy) else { throw Failure.corrupted }
        try store.update(after, account: account)
        guard try store.read(account, context: nil) == after else {
            try? store.update(before, account: account)
            throw Failure.corrupted
        }
        return true
    }

    /// A purga das carteiras da lista, no destravar (o iOS e o Android chamam a mesma). Para cada candidata, o registro e aberto
    /// para ver se ainda tem a passphrase de uma versao anterior. Os fatos sobre a que tem (fora de NFKD; nao da a raiz da
    /// criacao) vao a `saveMarks`, que os grava nos metadados antes de ela sair: sem as marcas gravadas (`false`), as marcadas
    /// esperam o proximo destravar, como antes. As outras saem do cofre na hora.
    ///
    /// Devolve as carteiras com o registro conferido sem passphrase: as que nao tinham e as limpas agora. So elas ganham a marca
    /// `passphrasePurged` de quem chama, e deixam de ter a entropia decifrada a cada destravar. A que nao abriu (chaveiro mudo,
    /// registro que falta ou estragado) e a que a limpeza nao gravou ficam de fora, e sao tentadas no proximo.
    public func purgeListed(_ candidates: [PassphrasePurgeCandidate], rk: SecureBytes,
                            saveMarks: ([PassphrasePurgeMark]) -> Bool) -> Set<UUID> {
        var clean: Set<UUID> = []
        var found: [PassphrasePurgeMark] = []
        for candidate in candidates {
            let stored: StoredPassphrase
            do { stored = try storedPassphrase(walletID: candidate.id, rk: rk, fingerprint: candidate.fingerprint) } catch { continue }
            switch stored {
            case .none: clean.insert(candidate.id)
            case .present(let legacy, let verified): found.append(PassphrasePurgeMark(id: candidate.id, legacy: legacy, verified: verified))
            }
        }
        let marks = found.filter(\.needsMark)
        let marked = marks.isEmpty || saveMarks(marks)
        for item in found where marked || !item.needsMark {
            // Devolve falso quando ja nao havia (outra limpeza chegou antes): limpo do mesmo jeito.
            if (try? purgePassphrase(walletID: item.id, rk: rk)) != nil { clean.insert(item.id) }
        }
        return clean
    }

    /// Os registros deste cofre (para achar os sem carteira na lista, que um gravar que parou no meio
    /// deixou numa versao anterior). So o chaveiro do iPhone sabe lista-los. Se o chaveiro nao conseguiu
    /// listar, e erro: nunca uma lista vazia.
    public func storedWalletIDs() throws -> [UUID] {
        try store.accounts(prefix: "seed.").compactMap { UUID(uuidString: String($0.dropFirst("seed.".count))) }
    }

    /// A varredura dos registros sem carteira na lista (`listed`): tira deles a passphrase antiga, como
    /// as carteiras da lista ja tiveram. Roda uma vez por versao instalada (quem chama guarda a marca):
    /// com `alreadyDone`, nada e lido. `done` so quando a listagem e cada limpeza deram certo; se algo
    /// falhou, `retryLater` e a marca fica desligada, para a proxima abertura tentar de novo.
    ///
    /// O registro que a RK de hoje nao abre (o AEAD recusou, num registro do tamanho e da versao certos) e de um cofre anterior
    /// (o chaveiro do iPhone guarda os itens depois de o app sair): nada mais o abre, e ele pode levar a passphrase de antes.
    /// Sai do chaveiro (auditoria de 06/12/2026). Qualquer outro erro (tamanho ou versao estranhos, chaveiro mudo, a limpeza
    /// que nao gravou) continua no `retryLater`, e o registro fica.
    public func sweepOrphans(listed: Set<UUID>, rk: SecureBytes, alreadyDone: Bool) -> OrphanSweep {
        guard !alreadyDone else { return .skipped }
        // A RK de antes de uma troca em andamento nao abre o que ja passou para a nova: o "recusado" dela nao quer dizer cofre
        // anterior. Fica para o proximo destravar.
        let current: Bool = {
            lock.lock(); defer { lock.unlock() }
            return (try? refuseStaleLocked(rk)) != nil
        }()
        guard current else { return .retryLater }
        // Com a troca da RK em andamento (o diario de pe, ou o chaveiro que nao sabe dizer), nada e apagado por "a RK de hoje
        // nao abre": um registro fora da lista pode estar na RK de antes, esperando a passagem (revisao de 08/12/2026). Fica
        // para depois de a troca terminar.
        guard store.probe(RootKeyVault.Account.rotationJournal) == .absent else { return .retryLater }
        guard let stored = try? storedWalletIDs() else { return .retryLater }
        var ok = true
        for id in stored where !listed.contains(id) {
            do {
                _ = try purgePassphrase(walletID: id, rk: rk)
            } catch Failure.corrupted where refusedByKey(walletID: id, rk: rk) {
                let account = Self.account(id)
                // O apagado deixa sobra fisica: a marca da troca da RK antes, como na purga. Sob a trava, conferido de novo que a
                // RK de hoje nao o abre (uma troca pode ter regravado o registro no meio).
                lock.lock()
                defer { lock.unlock() }
                guard refusedByKey(walletID: id, rk: rk) else { ok = false; continue }
                do { try RootKeyVault.requestKeyRotation(in: store) } catch { ok = false; continue }
                do { try store.delete(account) } catch { ok = false; continue }
                if store.probe(account) != .absent { ok = false }
            } catch {
                ok = false
            }
        }
        return ok ? .done : .retryLater
    }

    /// A troca da RK (`RootKeyVault`, a marca `rk.girar`): o registro que abre com `old` e regravado sob `new`, com sais e DEK
    /// novos, conferido em memoria antes de gravar e lido de volta depois (se nao bate, o de antes volta e o erro sobe). O que
    /// ja abre com `new`, o que nao existe e o que nenhuma das duas abre (de um cofre anterior) ficam como estao. Idempotente:
    /// a queda no meio deixa cada registro numa das duas, e rodar de novo termina.
    func reencrypt(walletID: UUID, from old: SecureBytes, to new: SecureBytes) throws {
        lock.lock(); defer { lock.unlock() }
        let account = Self.account(walletID)
        guard let before = try store.read(account, context: nil) else { return }
        if case .record(let record) = Self.unseal(before, walletID: walletID, rk: new) {
            record.wipe()
            return
        }
        guard case .record(let record) = Self.unseal(before, walletID: walletID, rk: old) else { return }
        defer { record.wipe() }
        let after = try sealRecord(record, walletID: walletID, rk: new)
        guard case .record(let check) = Self.unseal(after, walletID: walletID, rk: new) else { throw Failure.corrupted }
        let same = Hash.constantTimeEqual(check, record)
        check.wipe()
        guard same else { throw Failure.corrupted }
        try store.update(after, account: account)
        guard try store.read(account, context: nil) == after else {
            try? store.update(before, account: account)
            throw Failure.corrupted
        }
    }

    /// O registro abre com esta RK (para os testes e a troca). So le.
    func opens(walletID: UUID, rk: SecureBytes) -> Bool {
        guard let blob = try? store.read(Self.account(walletID), context: nil),
              case .record(let record) = Self.unseal(blob, walletID: walletID, rk: rk) else { return false }
        record.wipe()
        return true
    }

    /// O registro guardado tem o tamanho e a versao certos, e o AEAD de uma das camadas recusa com esta RK. Qualquer outra
    /// resposta (abriu, nao existe, nao foi lido, formato estranho): falso.
    func refusedByKey(walletID: UUID, rk: SecureBytes) -> Bool {
        guard let blob = try? store.read(Self.account(walletID), context: nil) else { return false }
        switch Self.unseal(blob, walletID: walletID, rk: rk) {
        case .refused: return true
        case .record(let record):
            record.wipe()
            return false
        case .malformed: return false
        }
    }

    /// O segredo sem a passphrase; com `includeOld`, a de uma versao anterior, a parte (de quem chama,
    /// que zera), e se ela estava fora de NFKD. Sem ele, a antiga nem e copiada nem passa pelo NFKD.
    private func openRecord(walletID: UUID, rk: SecureBytes, includeOld: Bool) throws -> (secret: WalletSecret, old: SecureBytes?, legacy: Bool?) {
        guard let blob = try store.read(Self.account(walletID), context: nil) else { throw Failure.notFound }
        return try openBlob(blob, walletID: walletID, rk: rk, includeOld: includeOld)
    }

    /// O registro decifrado (de quem chama, que zera), ou por que nao abriu: `malformed` (tamanho ou versao) ou `refused` (o AEAD
    /// de uma das camadas recusou com esta RK).
    private enum Unsealed {
        case record(SecureBytes)
        case malformed
        case refused
    }

    private static func unseal(_ blob: Data, walletID: UUID, rk: SecureBytes) -> Unsealed {
        let bytes = [UInt8](blob)
        guard bytes.count == blobLength, bytes[0] == version else { return .malformed }
        let walletSalt = Array(bytes[1..<33])
        let wrapped = Array(bytes[33..<81])
        let seedSalt = Array(bytes[81..<113])
        let sealed = Array(bytes[113...])

        let wrapKey = Self.kek(rk: rk, salt: walletSalt, walletID: walletID)
        guard var dekData = try? ChaChaPoly.open(
            ChaChaPoly.SealedBox(nonce: zeroNonce, ciphertext: Data(wrapped.prefix(32)), tag: Data(wrapped.suffix(16))),
            using: wrapKey, authenticating: aad(walletID, type: 0x01)
        ) else { return .refused }
        let dek = SecureBytes.consuming(&dekData)
        defer { dek.wipe() }

        guard var plain = try? ChaChaPoly.open(
            ChaChaPoly.SealedBox(nonce: zeroNonce, ciphertext: Data(sealed.prefix(recordLength)), tag: Data(sealed.suffix(16))),
            using: seedKey(dek: dek, salt: seedSalt), authenticating: aad(walletID, type: 0x02)
        ) else { return .refused }
        return .record(SecureBytes.consuming(&plain))
    }

    private func openBlob(_ blob: Data, walletID: UUID, rk: SecureBytes, includeOld: Bool) throws -> (secret: WalletSecret, old: SecureBytes?, legacy: Bool?) {
        guard case .record(let record) = Self.unseal(blob, walletID: walletID, rk: rk) else { throw Failure.corrupted }
        defer { record.wipe() }

        return try record.withUnsafeBytes { raw -> (secret: WalletSecret, old: SecureBytes?, legacy: Bool?) in
            let r = raw.bindMemory(to: UInt8.self)
            guard r.count == Self.recordLength, r[0] == Self.version else { throw Failure.corrupted }
            let entropyLength = Int(r[2])
            guard let language = BIP39Language(storageCode: r[1]), [16, 20, 24, 28, 32].contains(entropyLength) else {
                throw Failure.corrupted
            }
            let entropy = SecureBytes(capacity: entropyLength)
            entropy.append(contentsOf: UnsafeBufferPointer(rebasing: r[3..<(3 + entropyLength)]))
            let at = 3 + entropyLength
            let passLength = Int(r[at]) << 8 | Int(r[at + 1])
            guard passLength <= Self.maxPassphraseBytes, at + 2 + passLength <= r.count else {
                entropy.wipe()
                throw Failure.corrupted
            }
            // A passphrase de uma versao anterior nunca entra no segredo: so vai a parte, para a purga conferir antes de
            // apagar e dizer se ela estava fora de NFKD. O registro, o `defer` zera.
            var old: SecureBytes?
            var legacy: Bool?
            if includeOld, passLength > 0 {
                let copy = SecureBytes(capacity: passLength)
                copy.append(contentsOf: UnsafeBufferPointer(rebasing: r[(at + 2)..<(at + 2 + passLength)]))
                let normalized = BIP39.nfkd(copy)
                legacy = !Hash.constantTimeEqual(normalized, copy)
                normalized.wipe()
                old = copy
            }
            return (WalletSecret(entropy: entropy, language: language, passphrase: SecureBytes(capacity: 1)), old, legacy)
        }
    }

    // MARK: Chaves

    static let zeroNonce = try! ChaChaPoly.Nonce(data: Data(repeating: 0, count: 12))  // swiftlint:disable:this force_try

    static func kek(rk: SecureBytes, salt: [UInt8], walletID: UUID) -> SymmetricKey {
        let ikm = rk.withUnsafeBytes { SymmetricKey(data: $0) }
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm, salt: salt,
            info: Array("escalibur-wallet/v1/dek".utf8) + uuidBytes(walletID), outputByteCount: 32
        )
    }

    static func seedKey(dek: SecureBytes, salt: [UInt8]) -> SymmetricKey {
        let ikm = dek.withUnsafeBytes { SymmetricKey(data: $0) }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: Array("escalibur-wallet/v1/seed".utf8), outputByteCount: 32)
    }

    static func aad(_ id: UUID, type: UInt8) -> Data {
        Data(uuidBytes(id) + [version, type])
    }

    static func uuidBytes(_ id: UUID) -> [UInt8] {
        withUnsafeBytes(of: id.uuid) { Array($0) }
    }

    static func randomBytes(_ count: Int) throws -> [UInt8] {
        try SecureBytes.random(count: count).withUnsafeBytes { Array($0) }
    }
}

/// A chave de indice: protege os metadados (nomes, enderecos, xpubs, catalogo,
/// historico de ordens), que sao dado de privacidade, nao segredo. Vive em memoria
/// enquanto o app esta destrancado.
public enum IndexCipher {
    public static func key(from rk: SecureBytes) -> SymmetricKey {
        let ikm = rk.withUnsafeBytes { SymmetricKey(data: $0) }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: [UInt8](), info: Array("escalibur-wallet/v1/index".utf8), outputByteCount: 32)
    }

    /// Cifra com subchave por gravacao: `salt(32) ‖ ciphertext ‖ tag`.
    public static func seal(_ plain: Data, key: SymmetricKey) throws -> Data {
        let salt = try WalletVault.randomBytes(32)
        let subkey = HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt, info: Array("escalibur-wallet/v1/metadados".utf8), outputByteCount: 32)
        let sealed = try ChaChaPoly.seal(plain, using: subkey, nonce: WalletVault.zeroNonce)
        return Data(salt) + sealed.ciphertext + sealed.tag
    }

    /// A chave de indice nao abre o arquivo que esta gravado: e de antes de uma troca da RK (uma sessao que ficou aberta, um
    /// destravar que correu junto). Gravar por cima deixaria os metadados ilegiveis para sempre quando a troca terminasse.
    public struct StaleKey: Error, Equatable {}

    /// Cifra `plain` para gravar por cima de `current`, o arquivo que esta no disco agora (revisao de 07/12/2026): so se ele nao
    /// existe ou abre com `key`. Os dois apps chamam sob a trava dos metadados, a mesma da troca da RK.
    public static func seal(_ plain: Data, key: SymmetricKey, over current: Data?) throws -> Data {
        if let current {
            do { _ = try open(current, key: key) } catch { throw StaleKey() }
        }
        return try seal(plain, key: key)
    }

    public static func open(_ blob: Data, key: SymmetricKey) throws -> Data {
        guard blob.count >= 48 else { throw WalletVault.Failure.corrupted }
        let salt = [UInt8](blob.prefix(32))
        let subkey = HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt, info: Array("escalibur-wallet/v1/metadados".utf8), outputByteCount: 32)
        let body = blob.dropFirst(32)
        return try ChaChaPoly.open(
            ChaChaPoly.SealedBox(nonce: WalletVault.zeroNonce, ciphertext: body.dropLast(16), tag: body.suffix(16)),
            using: subkey
        )
    }
}

extension SecureBytes {
    /// Move o conteudo de um `Data` que saiu de uma API para o buffer seguro, e zera
    /// a origem.
    public static func consuming(_ data: inout Data) -> SecureBytes {
        let out = SecureBytes(capacity: max(data.count, 1))
        data.withUnsafeMutableBytes { raw in
            out.append(contentsOf: raw.bindMemory(to: UInt8.self).withMemoryRebound(to: UInt8.self) { UnsafeBufferPointer($0) })
            if let base = raw.baseAddress { memset_s(base, raw.count, 0, raw.count) }
        }
        return out
    }
}

/// O que a varredura dos registros sem carteira fez, para quem guarda a marca.
public enum OrphanSweep: Sendable, Equatable {
    /// Ja tinha rodado nesta versao: nada foi lido.
    case skipped
    /// Listou e limpou tudo o que tinha de limpar: a marca desta versao pode ser gravada.
    case done
    /// A listagem ou uma limpeza falhou: a marca fica desligada.
    case retryLater
}

/// Uma carteira da lista na purga do destravar (`WalletVault.purgeListed`): o id e a raiz da criacao (o fingerprint BIP-32),
/// quando os metadados a tem.
public struct PassphrasePurgeCandidate: Sendable, Equatable {
    public let id: UUID
    public let fingerprint: [UInt8]?

    public init(id: UUID, fingerprint: [UInt8]?) {
        self.id = id
        self.fingerprint = fingerprint
    }
}

/// O que a purga achou no registro de uma carteira da lista: havia a passphrase de uma versao anterior, fora de NFKD
/// (`legacy`) ou nao, e dando a raiz da criacao (`verified`) ou nao.
public struct PassphrasePurgeMark: Sendable, Equatable {
    public let id: UUID
    public let legacy: Bool
    public let verified: Bool

    public init(id: UUID, legacy: Bool, verified: Bool) {
        self.id = id
        self.legacy = legacy
        self.verified = verified
    }

    /// Deixa marca nos metadados (`legacyCardanoPassphrase`, `passphraseUnverified`), gravada antes de ela sair.
    public var needsMark: Bool { legacy || !verified }
}

/// Os arquivos do cofre do Android (`Cofre.kt`): cada item e o arquivo `<sha256("escalibur-wallet/android/v1/conta\0" + conta)>.item`,
/// com versao (1), protecao (1), iv (12), o conteudo cifrado e a tag (16). La nao ha listagem por conta (o nome e um hash), e o
/// registro de carteira sem carteira na lista, que uma versao anterior deixou ao parar no meio de gravar (ate 05/11/2026 com a
/// passphrase dentro), nunca era limpo. O nucleo do Android lista nomes e tamanhos, sem ler conteudo, e decide aqui o que sai.
public enum AndroidVaultFiles {
    /// O tamanho do arquivo de um registro de carteira: 2 + 12 + 449 + 16 = 479 bytes.
    public static let walletRecordFileSize = 2 + 12 + WalletVault.blobLength + 16

    /// O nome do arquivo de uma conta, como o `arquivo(conta)` do Cofre.kt.
    public static func fileName(account: String) -> String {
        Hex.encode(Hash.sha256(Array("escalibur-wallet/android/v1/conta\u{0}\(account)".utf8))) + ".item"
    }

    /// 64 digitos hex minusculos e ".item": so o nome que o Cofre.kt da a um item.
    public static func isItemName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard bytes.count == 64 + 5, name.hasSuffix(".item") else { return false }
        return bytes.prefix(64).allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// O nome de item e ".novo": o temporario do `gravarAtomico` do Cofre.kt, que sobra quando o processo morre entre escrever
    /// e trocar. Nada le um `.novo`; o proximo gravar da mesma conta o sobrescreve.
    public static func isTemporaryName(_ name: String) -> Bool {
        name.hasSuffix(".novo") && isItemName(String(name.dropLast(5)))
    }

    /// As contas de `required` da varredura: o registro de cada carteira com chave neste app (quem chama deixa de fora a de so
    /// observar e a fria, `isWatchOnly`) que o cofre responde que existe. A carteira da lista sem registro fica de fora: antes
    /// ela fazia `orphans` dar nil para sempre, e a sobra com passphrase nunca saia. Ela continua em `known`. O "nao sei" de
    /// qualquer uma da nil: a varredura sai sem apagar e sem marcar, e o proximo destravar tenta de novo.
    public static func presentRecords(wallets: [UUID], probe: (UUID) -> ItemState) -> [String]? {
        var present: [String] = []
        for id in wallets {
            switch probe(id) {
            case .present: present.append(WalletVault.account(id))
            case .absent: continue
            case .unknown: return nil
            }
        }
        return present
    }

    /// O que a varredura apaga: os registros de carteira sem conta (`records`, que o Cofre.kt so apaga com o tamanho de um
    /// registro e o cabecalho dele) e as sobras `.item.novo` (`temporaries`, de qualquer tamanho, com o tamanho que a
    /// listagem viu). Os dois em ordem de nome.
    public struct Orphans: Sendable, Equatable {
        public let records: [String]
        public let temporaries: [String]

        public init(records: [String], temporaries: [String]) {
            self.records = records
            self.temporaries = temporaries
        }
    }

    /// Os arquivos que saem: nome de item, de nenhuma conta conhecida, com exatamente o tamanho de um registro de carteira; e,
    /// a parte, toda sobra `.item.novo` da listagem.
    ///
    /// Antes, a conta dos nomes e conferida nesta mesma listagem: o arquivo de cada conta de `required` (os registros que o
    /// cofre respondeu que existem, das carteiras da lista) esta aqui, e o de ao menos uma de `anyOf` (os embrulhos da RK, que
    /// existem com o cofre aberto) tambem. Sem isso (o nome calculado de outro jeito, a listagem incompleta), nil: na duvida,
    /// nada sai. `known` sao todas as outras contas que o nucleo grava; as de `required` e `anyOf` tambem contam.
    ///
    /// Invariante de seguranca: todo registro que tem de sobreviver precisa ter a conta em `known`, e quem chama monta `known`
    /// com os metadados gravados em disco no destravar, nunca com uma lista filtrada nem com uma carteira que so existe na
    /// sessao. Um destravar que abre com parte das carteiras (a ideia do "PIN falso", que abriria sem as carteiras com
    /// passphrase) apagaria aqui o registro das escondidas: ele nunca pode chamar esta varredura com a lista filtrada. A carteira
    /// sem chave neste app (a de so observar e, quando chegar ao Android, a fria) nao tem registro: fica fora de `required`
    /// (o `isWatchOnly`, como no iOS em App/EscaliburWallet/Services/Metadata.swift) e dentro de `known`.
    public static func orphans(listing: [String: Int], known: [String], required: [String], anyOf: [String]) -> Orphans? {
        guard !anyOf.isEmpty,
              required.allSatisfy({ listing[fileName(account: $0)] != nil }),
              anyOf.contains(where: { listing[fileName(account: $0)] != nil })
        else { return nil }
        let knownNames = Set((known + required + anyOf).map { fileName(account: $0) })
        let records = listing.filter { name, size in
            size == walletRecordFileSize && isItemName(name) && !knownNames.contains(name)
        }.keys.sorted()
        let temporaries = listing.keys.filter(isTemporaryName).sorted()
        return Orphans(records: records, temporaries: temporaries)
    }
}
