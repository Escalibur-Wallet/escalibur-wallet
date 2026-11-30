#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import EscaliburCore
import Foundation
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif

/// A chave raiz (RK) e os dois caminhos que a destrancam: PIN e biometria.
///
/// ```
/// PIN ─Argon2id─► AP ─┬─(senha de aplicativo do item)─► item rk.pin
///                     ├─HKDF─► senha da chave do PIN no SE
///                     └─HKDF─► K_pin
/// item rk.pin = embrulho(chave do PIN no SE, ChaChaPoly(K_pin, RK)) ─SE+senha─► ─K_pin─► RK
/// Face ID (decisao no SEP) ─► item rk.bio = embrulho(K_bio, RK) ─SE─► RK
/// ```
///
/// Formato 2 do slot (auditoria 3, A1): a chave do SE que embrulha o slot tem senha de
/// aplicativo derivada do PIN, entao o SE so desembrulha com o PIN certo. Quem tirar uma
/// copia do slot nao consegue mais testar PINs fora do aparelho depois de uma unica
/// chamada ao SE: cada chute passa pelo SE deste iPhone, mais um Argon2id. O formato 1
/// (chave do aparelho sem senha) migra no primeiro PIN certo.
///
/// **Nao existe verificador de PIN gravado em lugar nenhum.** O PIN errado e recusado
/// pelo chaveiro, que nao devolve o item sem a senha de aplicativo certa, e de novo
/// pela camada interna, que so abre com a chave derivada do PIN. A camada interna e o
/// que garante o desenho mesmo se a senha de aplicativo for so uma regra de acesso e
/// nao entrar na chave do item: quem copiar o item e conseguir usar o SE deste aparelho
/// ainda precisa do PIN, e cada chute custa um Argon2id de 256 MiB
/// (docs/seguranca.md §2).
public final class RootKeyVault: @unchecked Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case notSetUp
        case alreadySetUp
        case wrongPIN(remainingBeforeWipe: UInt32?)
        case throttled(seconds: TimeInterval)
        /// Nao sao 4 nem 6 digitos de 0 a 9.
        case malformedPIN
        case biometryNotEnabled
        /// O cadastro de rostos mudou desde que o Face ID foi ligado: o slot foi
        /// apagado e religar exige o PIN.
        case biometryChanged
        /// O Face ID nao abriu desta vez (cancelou, nao reconheceu, bloqueio do
        /// sistema). O slot continua; o caminho agora e o PIN.
        case cancelled
        /// Apagar apos erros disparou: tudo foi destruido.
        case wiped
        /// O iPhone reiniciou (ou a bateria acabou) desde o ultimo PIN: o Face ID so volta
        /// a valer depois do PIN digitado, como no proprio iPhone.
        case pinRequiredAfterRestart
        /// O Face ID caiu ou foi religado ha pouco: ver as palavras, lacrar o envelope e
        /// remover carteira esperam `seconds` (`PINPolicy.biometryLossHold`). No modo
        /// reforcado com "Esperar 24 horas", o cadastro de rostos mudou: tudo menos abrir o
        /// app espera.
        case biometryHold(seconds: TimeInterval)
        /// O Face ID caiu sem o dono pedir e ainda nao foi religado: o que pede PIN e rosto
        /// fica recusado ate religar (e a espera conta a partir dai). Nunca volta sozinho a
        /// pedir so o PIN.
        case biometryRequired
        /// O Face ID nao esta disponivel agora (tirado do app, Espelhamento do iPhone, falha
        /// passageira do sistema). Nada e apagado; o que pede PIN e rosto recusa.
        case biometryUnavailable
        case storage
        /// Modo reforcado ligado: o caminho e `unlockHardened`, nunca o PIN so nem o rosto so.
        case hardenedModeActive
        case notHardened
        /// Modo reforcado: o rosto nao confirmou. Contou como tentativa.
        case biometryNotConfirmed(remainingBeforeWipe: UInt32?)
        /// O Face ID esta bloqueado pelo sistema (5 erros): nada foi tentado nem contado.
        case biometryLockedOut
        /// Modo reforcado sem a trava: nenhum rosto cadastrado no Face ID agora. Nada foi
        /// tentado, contado nem apagado; volta a abrir com um rosto cadastrado.
        case biometryNotEnrolled
        /// Modo reforcado: a chave do rosto que a politica usa sumiu (com a trava, o cadastro
        /// de rostos mudou) e o rk.and nao abre mais. Nada foi apagado; o caminho e restaurar
        /// pelas palavras.
        case hardenedSlotLost
        /// Modo reforcado: a chave do rosto existe e o SE recusou abrir a camada de fora por um
        /// erro que nao vem do Face ID (uma redefinicao do Face ID interrompida, por exemplo).
        /// Nao conta tentativa e nao apaga nada.
        case hardenedFaceKeyFailed
        case hardenedBlocked(HardenedBlocker)
        /// O modo calculadora esta ligado: desligar o Face ID deixaria a calculadora abrir so com
        /// o PIN. Desligue o modo antes.
        case calculatorModeOn
    }

    /// O que impede ligar o modo reforcado agora.
    public enum HardenedBlocker: Sendable, Equatable { case biometryOff, changePending, legacySlot, biometryUnavailable }

    enum Account {
        static let pinKDF = "pin.kdf"
        /// Quantos digitos tem o PIN do slot (1 byte), para a tela saber quando o PIN
        /// acabou sem gastar tentativa. Sem o item, 6: o tamanho de antes da escolha.
        static let pinLength = "pin.digitos"
        static let rootByPIN = "rk.pin"
        static let rootByBiometry = "rk.bio"
        static let biometryState = "bio.estado"
        /// O prazo da espera depois que o Face ID caiu ou foi religado (`HoldRecord`).
        static let biometryHold = "bio.espera"
        /// O pedido de apagar tudo por "Esqueci o PIN", com o prazo no relogio monotono.
        static let forgotPIN = "esqueci.pedido"
        /// O Face ID caiu sem o dono pedir e ainda nao foi religado (1 byte). Sem prazo: so
        /// um `enableBiometry` que confere o rosto tira a marca.
        static let biometryLost = "bio.perdido"
        static let attempts = "pin.tentativas"
        static let wipeAfterErrors = "pin.apagar"
        static let pinBoot = "pin.boot"
        static let pendingSuffix = ".novo"
        /// Modo reforcado: o slot unico, PIN e rosto em camadas (docs/seguranca.md §2.6).
        static let rootHardened = "rk.and"
        /// O hash do cadastro de rostos que o modo reforcado conhece: o de quando a `kand.bio`
        /// nasceu (ou o de quando a politica passou a valer, na `.continue`). Na `.wait`,
        /// decide quando a vigia nao responde; nas outras, so classifica o erro.
        static let hardenedState = "and.estado"
        /// A espera do `.wait` depois que a vigia viu outro cadastro (`HardenedHold`).
        static let hardenedHold = "and.espera"
        /// O modo calculadora ligado (1 byte). Item comum: a raiz precisa saber, com o app
        /// travado, se mostra a calculadora, e o cofre, se o apagar depois de erros esta pausado.
        static let calculatorMode = "calc.modo"
        /// Modo calculadora com o Super Security: o bilhete de teste da `kand.pin`
        /// (`CalculatorTicket`), que confere o PIN antes do rosto.
        static let calculatorTicket = "and.calc"
    }

    /// O registro de custo do slot: sal (16), memoria (4), passadas (4), faixas (1) e, no
    /// formato 2, a versao (1).
    enum SlotFormat {
        static let legacyLength = 25
        static let version: UInt8 = 2
        static let length = 26
        /// Formato 3 (revisoes do cofre de 30/11/2026): o 2 com o rotulo da chave do SE que embrulhou o slot, para quando a
        /// etiqueta tem outra chave (uma sobra que o iOS nao deixou apagar). Sal (16) | memoria (4) | passadas (4) | faixas
        /// (1) | tamanho do rotulo (1) | rotulo | versao 3. So e gravado com sobra na etiqueta; sem ela, o 2 de sempre.
        static let labeledVersion: UInt8 = 3
        static let maxLabel = 64
        static let passwordInfo = Data("escalibur-wallet/v2/kpin.senha".utf8)
    }

    /// O registro de custo de um slot, nos tres formatos. Nil: nao e nenhum deles.
    struct SlotRecord: Equatable {
        let salt: [UInt8]
        let kdf: KDFParameters
        /// 1: chave do aparelho sem senha. 2: chave do PIN com senha, achada pela etiqueta, ou pelo rotulo (formato 3).
        let version: Int
        let label: Data?

        init?(_ data: Data) {
            let bytes = [UInt8](data)
            switch bytes.count {
            case SlotFormat.legacyLength:
                version = 1
                label = nil
            case SlotFormat.length where bytes.last == SlotFormat.version:
                version = 2
                label = nil
            default:
                guard bytes.count > SlotFormat.length, bytes.last == SlotFormat.labeledVersion else { return nil }
                let size = Int(bytes[25])
                guard (1...SlotFormat.maxLabel).contains(size), bytes.count == 25 + 1 + size + 1 else { return nil }
                version = 2
                label = Data(bytes[26..<26 + size])
            }
            salt = Array(bytes[0..<16])
            let memory = bytes[16..<20].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let passes = bytes[20..<24].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            kdf = KDFParameters(memoryKiB: memory, passes: passes, lanes: bytes[24])
        }

        /// Formato 2 sem rotulo; formato 3 com.
        static func encode(salt: [UInt8], kdf: KDFParameters, label: Data?) throws -> Data {
            var out = salt + kdf.memoryKiB.bigEndianByteArray + kdf.passes.bigEndianByteArray + [kdf.lanes]
            guard let label else { return Data(out + [SlotFormat.version]) }
            guard (1...SlotFormat.maxLabel).contains(label.count) else { throw Failure.storage }
            out.append(UInt8(label.count))
            out += [UInt8](label)
            out.append(SlotFormat.labeledVersion)
            return Data(out)
        }
    }

    /// A chave do SE de cada slot do PIN no formato 2.
    static func wrapSlot(_ suffix: String) -> WrapSlot { suffix.isEmpty ? .pin : .pinPending }

    /// A senha de aplicativo da chave do PIN no SE: derivada do AP, separada da chave da
    /// camada interna pelo `info`.
    ///
    /// Sai em buffer seguro, que quem chama zera; o `Data` que o SE pede so existe dentro
    /// de `withUnsafeData`, zerado na volta. Antes era um `Data` que ninguem zerava, e a
    /// senha do PIN no SE ficava no heap depois do uso (auditoria 4, C7-21).
    static func devicePassword(ap: SecureBytes, salt: [UInt8]) -> SecureBytes {
        let material = ap.withUnsafeBytes { SymmetricKey(data: $0) }
        return secure(HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: salt, info: SlotFormat.passwordInfo, outputByteCount: 32))
    }

    /// Os bytes de uma chave do CryptoKit num buffer seguro.
    static func secure(_ key: SymmetricKey) -> SecureBytes {
        let out = SecureBytes(capacity: key.bitCount / 8)
        key.withUnsafeBytes { out.append(contentsOf: $0.bindMemory(to: UInt8.self)) }
        return out
    }

    /// Camada interna do slot do PIN: versao, nonce (12), RK cifrada (32), tag (16).
    enum Inner {
        static let version: UInt8 = 1
        static let length = 1 + 12 + 32 + 16
        static let info = Data("escalibur-wallet/v1/rk.pin".utf8)
    }

    let store: any SecretStore
    let wrapper: any KeyWrapper
    /// O Face ID deste iPhone agora. Trocavel so nos testes, que rodam num Mac sem ele.
    var biometryAvailability: @Sendable () -> BiometryAvailability = { RootKeyVault.systemBiometryAvailability() }
    /// O Face ID para o modo reforcado e o hash do cadastro. Trocaveis so nos testes.
    var hardenedBiometryStatus: @Sendable () -> BiometryStatus = { RootKeyVault.systemBiometryStatus() }
    var hardenedDomainState: @Sendable () -> Data? = { RootKeyVault.biometryDomainState() }
    /// Custo fixo do PIN, so para os testes nao pagarem 256 MiB por chamada.
    private let fixedPINParameters: KDFParameters?
    private let lock = NSLock()
    /// O rosto do Super Security ja confirmado, a espera do PIN (`hardenedFace`). Sob `faceLock`, uma
    /// trava curta que nunca fica presa num pedido de biometria: descartar o rosto (o app travou ou foi
    /// para o fundo) nao espera o Face ID que esta na tela. No Android a resposta da biometria chega pela
    /// thread principal, e ela ficava parada esperando o cofre (auditoria de 03/11/2026). A ordem e
    /// sempre `lock` e depois `faceLock`, nunca o contrario.
    private let faceLock = NSLock()
    private var pendingFace: PendingFace?
    /// Sobe a cada descarte. Sob `faceLock`: o rosto que confirma depois de um descarte (o app foi para
    /// o fundo com o pedido na tela) nao fica valendo.
    private var faceEpoch: UInt64 = 0
    /// O recibo do ultimo ligar do modo calculadora (`CalculatorEnableReceipt`), so na memoria, sob `lock`: so ele
    /// desfaz a marca recem-gravada, uma vez e por pouco tempo.
    private var calculatorReceipt: (id: UUID, expires: TimeInterval)?
    /// A tela "Face ID desligado" da calculadora (`CalculatorNoticePass`), so na memoria, sob `faceLock`: sai com o
    /// rosto pendente, ao travar e ao ir para o fundo.
    private var calculatorNotice: (id: UUID, expires: TimeInterval, acknowledged: Bool)?

    public convenience init(store: any SecretStore, wrapper: any KeyWrapper) {
        self.init(store: store, wrapper: wrapper, pinParameters: nil)
    }

    init(store: any SecretStore, wrapper: any KeyWrapper, pinParameters: KDFParameters?) {
        self.store = store
        self.wrapper = wrapper
        self.fixedPINParameters = pinParameters
    }

    private var pinParameters: KDFParameters { fixedPINParameters ?? Self.calibratedPINParameters() }

    /// Existe algum slot do PIN? Quando o chaveiro nao consegue responder, a resposta
    /// e "sim": mandar o dono para o cadastro por causa de um erro de leitura e o
    /// caminho que um dia apagaria a chave do aparelho. O cadastro, por sua vez, so
    /// prossegue com um "nao existe" definitivo.
    public var isSetUp: Bool {
        let slots = [Account.rootByPIN, Account.rootByPIN + Account.pendingSuffix, Account.rootHardened].map(store.probe)
        return slots.contains(.present) || slots.contains(.unknown)
    }

    // MARK: Cadastro

    /// Primeiro PIN: cria K_dev, sorteia a RK, grava o slot do PIN e confere lendo de
    /// volta. Devolve a RK aberta, para o chamador derivar a chave de indice e criar a
    /// primeira carteira sem pedir o PIN de novo; quem recebe zera.
    public func setUp(pin: SecureBytes) throws -> SecureBytes {
        lock.lock(); defer { lock.unlock() }
        let slots = [Account.rootByPIN, Account.rootByPIN + Account.pendingSuffix, Account.rootByBiometry, Account.rootHardened].map(store.probe)
        guard !slots.contains(.unknown) else { throw Failure.storage }
        guard !slots.contains(.present) else { throw Failure.alreadySetUp }
        guard Self.isWellFormed(pin) else { throw Failure.malformedPIN }

        // Sem nenhum slot da RK, o que sobrou de um cadastro interrompido nao abre
        // nada: a K_dev orfa, o contador e as carteiras cifradas sob uma RK perdida.
        // Apagar aqui e explicito; `createKey` nunca substitui a K_dev sozinho.
        try discardOrphans()

        let rk = try SecureBytes.random(count: 32)
        do {
            try store.add(AttemptRecord.zero.encoded, account: Account.attempts, protection: .standard, context: nil)
            try writePINSlot(rk: rk, pin: pin, kdf: pinParameters, suffix: "")
            try confirm(pin: pin, suffix: "", matches: rk)
            recordPINThisBoot()
        } catch {
            rk.wipe()
            try? discardOrphans()
            throw error
        }
        return rk
    }

    private func discardOrphans() throws {
        WrapSlot.allCases.forEach(wrapper.deleteKey)
        do { try store.deleteAll() } catch { throw Failure.storage }
    }

    // MARK: Destrancar

    /// Destranca pelo PIN. O incremento de tentativa e gravado **antes** da avaliacao;
    /// se a gravacao falhar, a tentativa nao e avaliada (falha fechada).
    ///
    /// Com uma troca de PIN interrompida existem dois slots, e os dois sao tentados na
    /// mesma tentativa. O que abrir decide o desfecho: o antigo desfaz a troca, o novo
    /// a conclui.
    public func unlock(pin: SecureBytes) throws -> SecureBytes {
        lock.lock(); defer { lock.unlock() }
        return try unlockLocked(pin: pin)
    }

    /// `wipes` falso: o caminho da calculadora, em que o erro e mudo e nunca apaga (politica (ii) do
    /// adendo). Com `wipes` verdadeiro vale o limiar ativo, que o modo calculadora ligado pausa.
    private func unlockLocked(pin: SecureBytes, wipes: Bool = true) throws -> SecureBytes {
        switch securityMode {
        case .hardened: throw Failure.hardenedModeActive
        case .unknown: throw Failure.storage
        case .normal: break
        }
        let pendingAccount = Account.rootByPIN + Account.pendingSuffix
        let main = store.probe(Account.rootByPIN)
        let pending = store.probe(pendingAccount)
        guard main != .unknown, pending != .unknown else { throw Failure.storage }
        guard main == .present || pending == .present else { throw Failure.notSetUp }

        // PIN sem forma (envio duplo com o buffer vazio) nunca gasta tentativa.
        guard Self.isWellFormed(pin) else { throw Failure.malformedPIN }
        let record = try rebasedAttemptsLocked()
        let waiting = record.remaining()
        guard waiting <= 0 else { throw Failure.throttled(seconds: waiting) }

        let next = AttemptRecord.after(failures: record.failures + 1)
        do { try store.update(next.encoded, account: Account.attempts) } catch { throw Failure.storage }

        let candidates = [main == .present ? "" : nil, pending == .present ? Account.pendingSuffix : nil].compactMap { $0 }
        var opened: (rk: SecureBytes, suffix: String)?
        // Se algum slot avaliou o PIN nesta tentativa: so sem nenhuma avaliacao a tentativa volta. Antes, o principal recusava
        // o PIN e o pendente quebrado (registro ilegivel, chave que falta) devolvia a tentativa: com os dois slots, todo PIN
        // errado era conferido no principal e saia de graca, sem escada e sem apagar (lote 3, revisao 1, N1).
        var evaluated = false
        var unchecked = false
        for suffix in candidates where opened == nil {
            do {
                opened = (try readPINSlot(pin: pin, suffix: suffix, tidy: suffix.isEmpty), suffix)
            } catch Failure.wrongPIN {
                evaluated = true
            } catch is PINNotChecked {
                unchecked = true
            }
        }

        if opened == nil, unchecked, !evaluated {
            // O chaveiro trancou antes de conferir, ou nenhum slot chegou a avaliar: nada foi chutado, nem conta para o
            // apagar. O contador volta ao de antes, agora ou na proxima gravacao dele.
            refundAttemptLocked(to: record, counted: next)
            throw Failure.storage
        }

        guard let opened else {
            let threshold = wipes ? activeWipeThreshold : nil
            if let threshold, next.failures >= threshold {
                // "Apagado" so com o apagar conferido. Senao, o contador fica no limite, o erro e o de armazenamento de
                // sempre, e o proximo PIN errado tenta apagar de novo.
                guard wipeAllLocked() else { throw Failure.storage }
                throw Failure.wiped
            }
            let left = threshold.map { $0 - next.failures }
            throw Failure.wrongPIN(remainingBeforeWipe: left)
        }

        // Contador de volta a zero. Se falhar, o dono so espera mais na proxima vez.
        try? store.update(AttemptRecord.zero.encoded, account: Account.attempts)
        // O dono provou o PIN: um "Esqueci o PIN" pedido antes perde a validade.
        try? store.delete(Account.forgotPIN)
        recordPINThisBoot()
        // Um rk.and ao lado do rk.pin e uma transicao que nao chegou ao fim (ligar
        // interrompido antes do commit, ou desligar interrompido depois do rk.pin gravado).
        // O PIN acabou de provar o slot do modo normal: o rk.and sai.
        if store.probe(Account.rootHardened) == .present { discardHardenedLocked() }
        if pending == .present {
            if opened.suffix.isEmpty {
                deleteSlot(suffix: Account.pendingSuffix)
            } else {
                try? promotePendingLocked(rk: opened.rk, pin: pin)
            }
        }
        // Slot no formato 1: passa para o 2 agora que o PIN certo esta na mao. Falha aqui
        // nao tranca ninguem: antes do ponto sem volta o slot antigo continua o unico.
        if slotVersion(suffix: "") == 1 {
            try? migrateLocked(rk: opened.rk, pin: pin)
        } else {
            dropLegacyKeyIfDone()
        }
        return opened.rk
    }

    /// Com o principal no formato 2 e nenhuma troca pendente, a chave do aparelho antiga
    /// nao abre mais nada: sai.
    private func dropLegacyKeyIfDone() {
        guard slotVersion(suffix: "") == 2, store.probe(Account.rootByPIN + Account.pendingSuffix) == .absent,
              wrapper.hasKey(.device) else { return }
        wrapper.deleteKey(.device)
    }

    /// O formato do slot principal do PIN (1 ou 2), para a tela e os testes. So le.
    public var pinSlotFormat: Int? { slotVersion(suffix: "") }

    /// Quantos digitos pode ter o PIN que abre: o tamanho de cada slot que existe. Quase
    /// sempre um so; dois quando uma troca entre tamanhos diferentes foi interrompida antes
    /// do ponto sem volta (o PIN antigo desfaz, o novo conclui, e a tela aceita os dois).
    /// Sem o registro, 6 (slot de antes da escolha). Chaveiro mudo ou registro estranho:
    /// os dois tamanhos, nunca um chute, para a tela nao gastar tentativa fechando no
    /// tamanho errado. Nao e segredo (o iPhone tambem mostra quantos pontos o codigo tem).
    /// So le.
    public var pinLengths: Set<Int> {
        switch securityMode {
        case .unknown: return Set(PINPolicy.lengths)
        case .hardened:
            guard let record = try? readHardened() else { return Set(PINPolicy.lengths) }
            return [Int(record.header.pinLength)]
        case .normal: break
        }
        var lengths = Set<Int>()
        for suffix in ["", Account.pendingSuffix] {
            switch store.probe(Account.rootByPIN + suffix) {
            case .absent: continue
            case .unknown: return Set(PINPolicy.lengths)
            case .present:
                guard let length = slotLength(suffix: suffix) else { return Set(PINPolicy.lengths) }
                lengths.insert(length)
            }
        }
        return lengths.isEmpty ? [PINPolicy.digits] : lengths
    }

    private func slotLength(suffix: String) -> Int? {
        switch store.probe(Account.pinLength + suffix) {
        case .absent: return PINPolicy.digits
        case .unknown: return nil
        case .present:
            guard let data = try? store.read(Account.pinLength + suffix, context: nil), data.count == 1,
                  PINPolicy.lengths.contains(Int(data[0])) else { return nil }
            return Int(data[0])
        }
    }

    /// O formato do slot: 1 (chave do aparelho sem senha), 2 (chave do PIN com senha) ou
    /// nil (sem slot, registro ilegivel).
    func slotVersion(suffix: String) -> Int? {
        guard let data = try? store.read(Account.pinKDF + suffix, context: nil) else { return nil }
        return SlotRecord(data)?.version
    }

    /// O rotulo gravado do slot (formato 3), para os testes. So le.
    func slotLabel(suffix: String) -> Data? {
        guard let data = try? store.read(Account.pinKDF + suffix, context: nil) else { return nil }
        return SlotRecord(data)?.label
    }

    /// Formato 1 para 2 com o mesmo PIN, pelo mesmo caminho atomico da troca de PIN: o
    /// slot novo e gravado e conferido como pendente, o antigo so sai depois, e a chave
    /// do aparelho antiga so e apagada com o principal novo conferido.
    private func migrateLocked(rk: SecureBytes, pin: SecureBytes) throws {
        try replacePINLocked(rk: rk, newPIN: pin)
        dropLegacyKeyIfDone()
    }

    /// Destranca pelo Face ID. Bloqueia a thread enquanto o sistema pergunta: chamar
    /// fora do MainActor. O que autoriza e o SEP liberar a chave, nunca um booleano.
    public func unlockWithBiometry(reason: String) throws -> SecureBytes {
        lock.lock(); defer { lock.unlock() }
        return try unlockWithBiometryLocked(reason: reason)
    }

    /// Sob a trava: uma varredura do modo reforcado rodando ao lado de uma troca de PIN
    /// apagaria a geracao nova da chave do PIN (revisao do modo reforcado, M2). No
    /// reforcado so recusa; quem varre e `rebaseAttempts` e `unlockHardened`, sob a trava.
    private func unlockWithBiometryLocked(reason: String) throws -> SecureBytes {
        switch securityMode {
        case .hardened: throw Failure.hardenedModeActive
        case .unknown: throw Failure.storage
        case .normal: break
        }
        guard pinEnteredThisBoot else { throw Failure.pinRequiredAfterRestart }
        let blob: Data?
        do { blob = try store.read(Account.rootByBiometry, context: nil) } catch { throw Failure.storage }
        guard let blob else { throw Failure.biometryNotEnabled }
        // So a chave que o SE diz que nao existe derruba o Face ID. O chaveiro que nao sabe
        // dizer (um erro passageiro) recusa sem apagar nada: antes ele contava como queda, e o
        // dono perdia o Face ID e ganhava a espera de 24 horas sem ter mudado rosto nenhum
        // (caca de bugs de 25/10/2026, B4).
        switch wrapper.probeKey(.biometry) {
        case .present: break
        case .absent:
            try biometryLost()
            throw Failure.biometryChanged
        case .unknown: throw Failure.storage
        }
        let rk: SecureBytes
        do {
            rk = try wrapper.unwrap(blob, slot: .biometry, reason: reason)
        } catch {
            // So um cadastro de rostos diferente do gravado ao ligar, ou a chave que o
            // SEP ja destruiu, apagam o slot. Cancelar, nao reconhecer ou o bloqueio
            // temporario do sistema deixam tudo como esta.
            if biometryEnrollmentChanged || wrapper.probeKey(.biometry) == .absent {
                try biometryLost()
                throw Failure.biometryChanged
            }
            throw Failure.cancelled
        }
        // O dono abriu com o rosto: um "Esqueci o PIN" pedido antes perde a validade.
        try? store.delete(Account.forgotPIN)
        // O contador de PIN nao zera aqui: quem apresenta o rosto do dono a forca nao
        // ganha chutes de PIN de graca a cada Face ID (auditoria 2, B4). So o PIN certo zera.
        // A ancora do boot acompanha a oscilacao do kern.boottime: ainda e o mesmo boot
        // (conferido acima), so com o instante lido agora.
        recordPINThisBoot()
        return rk
    }

    /// A1: o que entrega ou destroi a carteira inteira (ver as palavras, lacrar o
    /// envelope, remover, desligar o Face ID) pede o PIN e, com o Face ID ligado, o rosto
    /// tambem. Quem viu o PIN e pegou o iPhone nao leva a frase; quem apresenta o rosto do
    /// dono a forca tambem nao. Sem o Face ID ligado, so o PIN.
    ///
    /// O PIN vem primeiro e conta tentativa como em `unlock`; o rosto e decidido no SEP,
    /// pelo slot da biometria, e as duas chaves raiz tem de ser a mesma. Nenhum dos dois
    /// caminhos cai para o codigo do iPhone.
    ///
    /// O Face ID que cai sem o dono pedir (cadastro de rostos mudou, Face ID tirado do app
    /// ou do iPhone) apaga o slot e comeca a espera de `PINPolicy.biometryLossHold`:
    /// durante ela, isto recusa antes de pedir qualquer coisa, mesmo com um Face ID
    /// religado. Sem a espera, o ladrao que viu o codigo do iPhone cadastrava o proprio
    /// rosto e passava com o PIN so. Chaveiro mudo recusa: nunca vira "Face ID desligado".
    public func unlockWithPINAndBiometry(pin: SecureBytes, reason: String) throws -> SecureBytes {
        lock.lock(); defer { lock.unlock() }
        return try unlockWithPINAndBiometryLocked(pin: pin, reason: reason)
    }

    private func unlockWithPINAndBiometryLocked(pin: SecureBytes, reason: String) throws -> SecureBytes {
        try checkPINAndBiometryAllowed()
        let slot = store.probe(Account.rootByBiometry)
        guard slot != .unknown else { throw Failure.storage }

        let rk = try unlockLocked(pin: pin)
        guard slot == .present else { return rk }
        do {
            // Face ID indisponivel agora nao e Face ID perdido: nada e apagado, e isto recusa
            // (revisao do A1: uma falha passageira, ou o Espelhamento, derrubava o slot).
            if biometryAvailability() == .gone { throw Failure.biometryUnavailable }
            let check = try unlockWithBiometryLocked(reason: reason)
            defer { check.wipe() }
            guard Hash.constantTimeEqual(check, rk) else { throw Failure.storage }
            return rk
        } catch {
            rk.wipe()
            throw error
        }
    }

    /// Quanto falta da espera do A1, para a tela avisar antes de pedir o PIN. Chaveiro mudo
    /// ou registro ilegivel: a espera cheia, nunca zero. So le.
    public var biometryHoldRemaining: TimeInterval {
        (try? biometryHoldRemainingChecked()) ?? PINPolicy.biometryLossHold
    }

    /// O que pede PIN e rosto pode ser tentado agora? Recusa na espera, e com o Face ID
    /// perdido e nao religado. Para a tela perguntar antes do PIN e da voz; o cofre confere
    /// de novo em `unlockWithPINAndBiometry`.
    public func checkPINAndBiometryAllowed() throws {
        // No reforcado nao existe slot do rosto do modo normal: a espera e a marca do A1
        // nao valem (e a varredura as apaga). Vale a espera do `.wait`.
        guard securityMode != .hardened else {
            try checkHardenedAllowed()
            return
        }
        let hold = try biometryHoldRemainingChecked()
        guard hold <= 0 else { throw Failure.biometryHold(seconds: hold) }
        switch store.probe(Account.biometryLost) {
        case .unknown: throw Failure.storage
        case .present: throw Failure.biometryRequired
        case .absent: break
        }
    }

    /// A espera que falta. Vencida, o registro sai. Ilegivel vale a espera cheia, e a
    /// abertura do app o regrava a partir de agora (`rebaseHoldLocked`).
    private func biometryHoldRemainingChecked() throws -> TimeInterval {
        switch store.probe(Account.biometryHold) {
        case .absent: return 0
        case .unknown: throw Failure.storage
        case .present:
            guard let data = try? store.read(Account.biometryHold, context: nil), let record = HoldRecord(data) else {
                return PINPolicy.biometryLossHold
            }
            let remaining = record.remaining()
            if remaining <= 0 { try? store.delete(Account.biometryHold) }
            return remaining
        }
    }

    /// O Face ID caiu sem o dono pedir: a espera e a marca de perdido sao gravadas
    /// primeiro, e so entao o slot sai. Se uma delas nao gravar, o slot fica: o rosto
    /// continua sem abrir, e o que pede PIN e rosto continua travado, em vez de passar com
    /// o PIN so.
    private func biometryLost() throws {
        try startHold()
        if store.probe(Account.biometryLost) != .present {
            try? store.add(Data([1]), account: Account.biometryLost, protection: .standard, context: nil)
        }
        guard store.probe(Account.biometryLost) == .present else { throw Failure.storage }
        dropBiometrySlot()
    }

    private func startHold() throws {
        let record = HoldRecord.startingNow().encoded
        if (try? store.update(record, account: Account.biometryHold)) == nil {
            try? store.add(record, account: Account.biometryHold, protection: .standard, context: nil)
        }
        guard store.probe(Account.biometryHold) == .present else { throw Failure.storage }
    }

    /// Depois de reiniciar, o prazo da espera gravado com o relogio monotonico antigo nao
    /// vale mais: recomeca cheio a partir de agora, como o das tentativas. Registro
    /// ilegivel tambem.
    private func rebaseHoldLocked() {
        guard store.probe(Account.biometryHold) == .present else { return }
        let record = (try? store.read(Account.biometryHold, context: nil)).flatMap { HoldRecord($0) }
        guard record == nil || record?.isFromAnotherBoot == true else { return }
        try? store.update(HoldRecord.startingNow().encoded, account: Account.biometryHold)
    }

    /// Quanto falta de espera, para a tela de bloqueio mostrar antes do toque. So le.
    public func throttleRemaining() -> TimeInterval {
        (try? readAttempts()?.remaining()) ?? 0
    }

    public func failureCount() -> UInt32 {
        (try? readAttempts()?.failures) ?? 0
    }

    /// Depois de reiniciar, o prazo gravado com o relogio monotonico antigo nao vale
    /// mais: a espera recomeca cheia a partir de agora. Chamado ao abrir e ao voltar
    /// para o app, os unicos pontos que gravam fora de uma tentativa.
    public func rebaseAttempts() {
        lock.lock(); defer { lock.unlock() }
        _ = try? rebasedAttemptsLocked()
        rebaseHoldLocked()
        rebaseHardenedHoldLocked()
        sweepHardenedLocked()
        sweepCalculatorTicketLocked()
        // O slot do rosto sem a chave do SE (cadastro de rostos trocado): a queda conta a
        // partir de quando o app a ve, nao de quando alguem resolve usar o Face ID.
        if securityMode == .normal, store.probe(Account.rootByBiometry) == .present, wrapper.probeKey(.biometry) == .absent { try? biometryLost() }
    }

    // MARK: Biometria

    /// O PIN foi digitado neste boot? Depois de reiniciar, o Face ID espera o PIN.
    public var pinEnteredThisBoot: Bool {
        guard let saved = try? store.read(Account.pinBoot, context: nil) else { return false }
        return PINPolicy.pinRecordValid([UInt8](saved), boot: PINPolicy.bootSession, uptime: PINPolicy.uptime)
    }

    private func recordPINThisBoot() {
        let current = Data(PINPolicy.pinRecord(boot: PINPolicy.bootSession, uptime: PINPolicy.uptime))
        if (try? store.update(current, account: Account.pinBoot)) == nil {
            try? store.add(current, account: Account.pinBoot, protection: .standard, context: nil)
        }
    }

    /// O slot do rosto existe (ou o chaveiro nao sabe dizer). A chave do SE pode ter
    /// sumido: e o primeiro uso do Face ID que descobre e comeca a espera. Antes era
    /// "slot e chave", e com a chave invalidada por um rosto novo o app mostrava o Face ID
    /// desligado, e religar sobrescrevia o slot do dono sem espera (revisao do A1).
    public var isBiometryEnabled: Bool { securityMode != .hardened && store.probe(Account.rootByBiometry) != .absent }

    /// Liga o Face ID e confere na hora: o slot novo tem de abrir com o rosto e devolver a
    /// mesma RK. Exige a RK aberta, ou seja, o PIN digitado agora.
    ///
    /// Religar por cima de um slot que existe conta como queda, e religar depois de uma
    /// queda comeca a espera do A1 a partir de agora: quem cadastrou o proprio rosto no
    /// iPhone nao ve a frase na hora so por ligar o Face ID com o PIN. O primeiro Face ID
    /// de um cofre que nunca o teve nao espera: antes dele, o PIN ja abria tudo.
    public func enableBiometry(rk: SecureBytes, reason: String = "") throws {
        guard securityMode == .normal else { throw Failure.hardenedModeActive }
        let slot = store.probe(Account.rootByBiometry)
        let lost = store.probe(Account.biometryLost)
        guard slot != .unknown, lost != .unknown else { throw Failure.storage }
        if slot == .present { try biometryLost() }
        let restarted = slot == .present || lost == .present

        try wrapper.createKey(.biometry)
        let blob = try wrapper.wrap(rk, slot: .biometry)
        do {
            try store.delete(Account.rootByBiometry)
            try store.add(blob, account: Account.rootByBiometry, protection: .standard, context: nil)
            try store.delete(Account.biometryState)
            if let state = Self.biometryDomainState() {
                try store.add(state, account: Account.biometryState, protection: .standard, context: nil)
            }
        } catch {
            dropBiometrySlot()
            throw Failure.storage
        }
        // A conferencia: sem ela o dono descobriria que o atalho nao funciona no dia em que
        // precisasse. Falhou, o slot novo sai, e a marca de perdido (se havia) fica.
        do {
            let check = try wrapper.unwrap(blob, slot: .biometry, reason: reason)
            defer { check.wipe() }
            guard Hash.constantTimeEqual(check, rk) else { throw Failure.storage }
        } catch {
            dropBiometrySlot()
            throw error is Failure ? error : Failure.cancelled
        }
        // Religar depois de uma queda: a espera comeca e a marca sai, nessa ordem e
        // conferidas. Se uma das duas falhar, o slot novo sai e a marca fica: o dono tenta
        // de novo, em vez de ficar com o Face ID ligado e o que pede os dois recusado para
        // sempre (segunda revisao do A1).
        if restarted {
            do {
                try startHold()
                try? store.delete(Account.biometryLost)
                guard store.probe(Account.biometryLost) == .absent else { throw Failure.storage }
            } catch {
                dropBiometrySlot()
                throw Failure.storage
            }
        }
    }

    /// Desliga o Face ID pelo dono: pede o PIN e o rosto (A1), porque com ele desligado o
    /// que pedia os dois passa a pedir so o PIN. Nunca toca o slot do PIN.
    public func disableBiometry(pin: SecureBytes, reason: String) throws {
        // Com o modo calculadora, o rosto depois do PIN e a porta de entrada (decisao do dono 7):
        // desligar o Face ID antes de desligar o modo nao vale. A marca ilegivel tambem recusa.
        guard store.probe(Account.calculatorMode) == .absent else { throw Failure.calculatorModeOn }
        let rk = try unlockWithPINAndBiometry(pin: pin, reason: reason)
        rk.wipe()
        dropBiometrySlot()
    }

    /// Tira o slot do rosto e a chave dele, sem pedir nada: so por dentro do cofre (queda,
    /// ligar que nao conferiu, desligar depois do PIN e do rosto).
    func dropBiometrySlot() {
        try? store.delete(Account.rootByBiometry)
        try? store.delete(Account.biometryState)
        wrapper.deleteKey(.biometry)
    }

    /// O cadastro de biometria mudou desde que o Face ID foi ligado aqui? Sem estado
    /// gravado ou sem biometria disponivel agora (bloqueio do sistema), a resposta e
    /// "nao se sabe", tratada como "nao mudou": nada e apagado por duvida.
    public var biometryEnrollmentChanged: Bool {
        guard let saved = try? store.read(Account.biometryState, context: nil), let now = Self.biometryDomainState() else {
            return false
        }
        return saved != now
    }

    static func biometryDomainState() -> Data? {
        #if !canImport(LocalAuthentication)
        return KeyPlatform.current.biometryState()
        #else
        let context = LAContext()
        defer { context.invalidate() }
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else { return nil }
        if #available(iOS 18.0, macOS 15.0, *) {
            return context.domainState.biometry.stateHash
        }
        return context.evaluatedPolicyDomainState
        #endif
    }

    /// O Face ID deste iPhone visto pelo app agora: sem rosto cadastrado ou tirado do app
    /// (`gone`), ou presente, inclusive no bloqueio temporario do sistema e em qualquer
    /// motivo que nao se sabe: nada e apagado por duvida.
    public enum BiometryAvailability: Sendable { case available, gone }

    static func systemBiometryAvailability() -> BiometryAvailability {
        #if !canImport(LocalAuthentication)
        switch KeyPlatform.current.biometry() {
        case .notEnrolled, .unavailable: return .gone
        case .ready, .lockedOut: return .available
        }
        #else
        let context = LAContext()
        defer { context.invalidate() }
        var error: NSError?
        guard !context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error), let error,
              error.domain == LAError.errorDomain else { return .available }
        switch LAError.Code(rawValue: error.code) {
        case .biometryNotEnrolled?, .biometryNotAvailable?: return .gone
        default: return .available
        }
        #endif
    }

    // MARK: Troca de PIN

    /// Troca atomica. O slot novo e gravado com sufixo e conferido; o ponto sem volta
    /// e apagar o slot antigo. Antes dele, qualquer falha desfaz a troca e o PIN antigo
    /// continua o unico. Depois dele, a troca esta feita: o slot pendente abre com o
    /// PIN novo, e se a promocao a principal falhar aqui, o proximo desbloqueio a
    /// conclui. Em nenhum instante o dono fica sem um slot que abre.
    public func changePIN(rk: SecureBytes, newPIN: SecureBytes) throws {
        lock.lock(); defer { lock.unlock() }
        try replacePINLocked(rk: rk, newPIN: newPIN)
        dropLegacyKeyIfDone()
    }

    private func replacePINLocked(rk: SecureBytes, newPIN: SecureBytes) throws {
        guard Self.isWellFormed(newPIN) else { throw Failure.malformedPIN }
        let pendingAccount = Account.rootByPIN + Account.pendingSuffix
        let main = store.probe(Account.rootByPIN)
        let pending = store.probe(pendingAccount)
        guard main != .unknown, pending != .unknown else { throw Failure.storage }
        if main == .absent, pending == .present {
            // A troca anterior passou do ponto sem volta e a promocao nao terminou (revisao 3, MEDIO-1): o pendente e o slot
            // em vigor, e o principal esta livre. O PIN novo vai para o principal, conferido; o ponto sem volta desta troca e
            // apagar o pendente. Antes disso, qualquer falha deixa o pendente como estava. Antes, isto recusava, e o dono nao
            // trocava mais o PIN nem ligava o Super Security.
            do {
                try writePINSlot(rk: rk, pin: newPIN, kdf: pinParameters, suffix: "")
                try confirm(pin: newPIN, suffix: "", matches: rk)
            } catch {
                try? store.delete(Account.rootByPIN)
                if store.probe(Account.rootByPIN) == .absent {
                    try? store.delete(Account.pinKDF)
                    try? store.delete(Account.pinLength)
                }
                throw error is Failure ? error : Failure.storage
            }
            // O ponto sem volta desta troca, conferido: o pendente (o PIN de antes) sai. Se ficar, o principal novo sai e a
            // troca falha com erro: o pendente continua o unico, como antes da chamada. Sem isso, a troca dizia que deu certo e o
            // PIN de antes, ainda abrindo o pendente, desfazia a troca no destravar seguinte (rodada 2, revisao 1, M1).
            // A volta so com o pendente comprovadamente ainda la; a sonda que nao sabe dizer nunca leva o principal novo, que
            // pode ser o unico slot (lote 3, revisao 1, N2). No pior caso ficam os dois slots abrindo, e o destravar resolve.
            try? store.delete(pendingAccount)
            switch store.probe(pendingAccount) {
            case .absent:
                break
            case .present:
                try? store.delete(Account.rootByPIN)
                if store.probe(Account.rootByPIN) == .absent {
                    try? store.delete(Account.pinKDF)
                    try? store.delete(Account.pinLength)
                }
                throw Failure.storage
            case .unknown:
                throw Failure.storage
            }
            deleteSlot(suffix: Account.pendingSuffix)
            return
        }
        // Uma troca interrompida antes do ponto sem volta se resolve no proximo desbloqueio, nao aqui.
        guard main == .present else { throw Failure.storage }
        switch pending {
        case .unknown: throw Failure.storage
        case .present: deleteSlot(suffix: Account.pendingSuffix)
        case .absent: break
        }

        do {
            try writePINSlot(rk: rk, pin: newPIN, kdf: pinParameters, suffix: Account.pendingSuffix)
            try confirm(pin: newPIN, suffix: Account.pendingSuffix, matches: rk)
            try store.delete(Account.rootByPIN)
        } catch {
            deleteSlot(suffix: Account.pendingSuffix)
            throw error is Failure ? error : Failure.storage
        }
        // Ponto sem volta passado: o PIN antigo nao abre mais nada.
        try? store.delete(Account.pinKDF)
        try? store.delete(Account.pinLength)
        try? promotePendingLocked(rk: rk, pin: newPIN)
    }

    /// Regrava o slot principal com o PIN que abriu o pendente, confere, e so entao
    /// apaga o pendente.
    private func promotePendingLocked(rk: SecureBytes, pin: SecureBytes) throws {
        if store.probe(Account.rootByPIN) == .present {
            try store.delete(Account.rootByPIN)
        }
        try writePINSlot(rk: rk, pin: pin, kdf: pinParameters, suffix: "")
        try confirm(pin: pin, suffix: "", matches: rk)
        deleteSlot(suffix: Account.pendingSuffix)
    }

    private func deleteSlot(suffix: String) {
        try? store.delete(Account.rootByPIN + suffix)
        try? store.delete(Account.pinKDF + suffix)
        try? store.delete(Account.pinLength + suffix)
        // A chave do SE do slot pendente vai junto; a do principal, nunca aqui: so a
        // gravacao de um principal novo a substitui.
        if !suffix.isEmpty { wrapper.deleteKey(.pinPending) }
    }

    private func confirm(pin: SecureBytes, suffix: String, matches rk: SecureBytes) throws {
        let check: SecureBytes
        do { check = try readPINSlot(pin: pin, suffix: suffix) } catch is PINNotChecked { throw Failure.storage }
        defer { check.wipe() }
        guard Hash.constantTimeEqual(check, rk) else { throw Failure.storage }
    }

    // MARK: Apagar

    /// Quantos PINs errados apagam tudo; nil e nunca. O registro antigo (um byte 1)
    /// valia 10.
    public var wipeThreshold: UInt32? {
        guard let data = try? store.read(Account.wipeAfterErrors, context: nil), data.count == 1 else { return nil }
        let value = UInt32(data[data.startIndex])
        if value == 1 { return 10 }
        return PINPolicy.wipeOptions.contains(value) ? value : nil
    }

    public var wipeAfterErrorsEnabled: Bool { wipeThreshold != nil }

    /// O limiar que vale agora. `wipeThreshold` e a escolha do dono, guardada; com o modo
    /// calculadora ligado ela fica pausada no app inteiro, e volta ao desligar (adendo, politica
    /// (ii)). A marca que o chaveiro nao sabe dizer tambem pausa: na duvida, nao apaga, como o
    /// registro ilegivel do proprio limiar.
    var activeWipeThreshold: UInt32? {
        guard store.probe(Account.calculatorMode) == .absent else { return nil }
        return wipeThreshold
    }

    /// O apagar depois de erros esta pausado pelo modo calculadora (ou o chaveiro nao sabe dizer).
    /// Para a tela de Seguranca dizer. So le.
    public var wipePausedByCalculator: Bool { store.probe(Account.calculatorMode) != .absent }

    /// Liga com um dos limites de `PINPolicy.wipeOptions`, ou desliga com nil.
    public func setWipeAfterErrors(_ threshold: UInt32?) throws {
        if let threshold, !PINPolicy.wipeOptions.contains(threshold) { throw Failure.storage }
        do {
            try store.delete(Account.wipeAfterErrors)
            if let threshold {
                try store.add(Data([UInt8(threshold)]), account: Account.wipeAfterErrors, protection: .standard, context: nil)
            }
        } catch {
            throw Failure.storage
        }
    }

    /// Destruicao criptografica: os slots da RK primeiro, depois as chaves do SE, a conferencia, e so entao o resto
    /// (`wipeAllLocked`). Devolve se conferiu; falso, nada alem dos slots e das chaves saiu, e `isSetUp` continua dizendo
    /// que ha cofre.
    @discardableResult
    public func wipeAll() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return wipeAllLocked()
    }

    // MARK: Esqueci o PIN

    /// "Esqueci o PIN" so apaga tudo 24 horas depois de pedido (revisao de seguranca do iPhone de
    /// 27/10/2026): antes, quem pegasse o aparelho destravado apagava todas as carteiras na hora, pela
    /// tela de bloqueio, sem PIN nenhum. O prazo conta no relogio monotono (adiantar a hora nao encurta);
    /// de outro boot, recomeca cheio. O PIN certo, ou o rosto, cancela o pedido.
    public static var forgotPINWait: TimeInterval { PINPolicy.biometryLossHold }

    /// nil: nada pedido. 0: pode apagar. Mais que 0: quanto falta.
    public var forgotPINEraseRemaining: TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        switch store.probe(Account.forgotPIN) {
        case .absent: return nil
        case .unknown: return Self.forgotPINWait
        case .present: break
        }
        guard let data = try? store.read(Account.forgotPIN, context: nil), let record = HoldRecord(data) else { return Self.forgotPINWait }
        if record.isFromAnotherBoot {
            try? store.update(HoldRecord.startingNow().encoded, account: Account.forgotPIN)
            return Self.forgotPINWait
        }
        return record.remaining()
    }

    /// O Super Security com a chave do rosto (ou do PIN) que nao existe mais: o cofre nao abre mais, com
    /// PIN nenhum, e apagar pela tela de bloqueio nao espera as 24 horas (nao ha o que proteger; revisao
    /// do Android de 27/10/2026).
    public var hardenedVaultLost: Bool {
        lock.lock(); defer { lock.unlock() }
        guard securityMode == .hardened, let record = try? readHardened() else { return false }
        do {
            try hardenedPreflight(record)
            return false
        } catch Failure.hardenedSlotLost {
            return true
        } catch {
            return false
        }
    }

    /// Comeca a espera, se ainda nao comecou.
    public func requestForgotPINErase() throws {
        lock.lock(); defer { lock.unlock() }
        switch store.probe(Account.forgotPIN) {
        case .present: return
        case .unknown: throw Failure.storage
        case .absent:
            do { try store.add(HoldRecord.startingNow().encoded, account: Account.forgotPIN, protection: .standard, context: nil) } catch { throw Failure.storage }
        }
    }

    public func cancelForgotPINErase() {
        lock.lock(); defer { lock.unlock() }
        try? store.delete(Account.forgotPIN)
    }

    /// Os embrulhos da RK: sem nenhum deles, chave nenhuma abre nada, saia ou nao saia do SE.
    static let rootAccounts = [Account.rootHardened, Account.rootByPIN, Account.rootByPIN + Account.pendingSuffix, Account.rootByBiometry]

    /// Devolve se o cofre foi destruido, conferido (revisao 1, M2; revisao 2, B2; revisao 3, MEDIO-3):
    /// 1. os embrulhos da RK primeiro, um a um (o `rk.pin` com a credencial so de apagar, no contexto mudo);
    /// 2. depois as chaves do SE, no melhor esforco;
    /// 3. a conferencia: cada `rk.*` ausente, com uma segunda tentativa para o que sobrou. So entao o resto do servico sai,
    ///    o contador de tentativas inclusive. Se algum `rk.*` ficou, nada mais sai: o contador e o resto ficam como estao, e
    ///    quem chama devolve o erro de armazenamento de sempre. Antes, cada passo engolia o erro, e um `rk.pin` que nao saia
    ///    com o `deleteAll` levando o contador transformava "apagar apos erros" em "zerar o contador", com o cofre abrindo no
    ///    PIN antigo.
    @discardableResult
    private func wipeAllLocked() -> Bool {
        discardFace()
        calculatorReceipt = nil
        for account in Self.rootAccounts { try? store.delete(account) }
        WrapSlot.allCases.forEach(wrapper.deleteKey)
        var left = Self.rootAccounts.filter { store.probe($0) != .absent }
        for account in left { try? store.delete(account) }
        left = Self.rootAccounts.filter { store.probe($0) != .absent }
        guard left.isEmpty else { return false }
        try? store.deleteAll()
        return true
    }

    // MARK: Interno

    private func readAttempts() throws -> AttemptRecord? {
        guard let data = try store.read(Account.attempts, context: nil) else { return nil }
        guard let record = AttemptRecord(data) else { throw Failure.storage }
        return record
    }

    /// O registro atual, com o prazo regravado se ele veio de outro boot. So chamado
    /// de caminhos que ja gravam. Registro ausente com slot presente e recriado: quem
    /// consegue apagar item do chaveiro deste app ja executa codigo aqui dentro, e o
    /// contador nunca foi barreira contra isso.
    /// A tentativa que nao foi conferida e o cofre nao conseguiu devolver na hora: no Android, a chave
    /// de armazenamento so grava com o celular desbloqueado, e o celular bloqueado no meio e justamente
    /// o caso (revisao do Android de 27/10/2026). Fica na memoria e e devolvida na proxima vez que o
    /// contador e lido para gravar, se ninguem contou nada depois. O processo que morre antes leva o
    /// pedido junto, e a tentativa fica contada (falha para o lado seguro).
    private var pendingRefund: (to: AttemptRecord, counted: UInt32)?

    private func refundAttemptLocked(to record: AttemptRecord, counted next: AttemptRecord) {
        if (try? store.update(record.encoded, account: Account.attempts)) != nil {
            pendingRefund = nil
        } else {
            pendingRefund = (record, next.failures)
        }
    }

    private func rebasedAttemptsLocked() throws -> AttemptRecord {
        let current: AttemptRecord?
        do { current = try readAttempts() } catch { throw Failure.storage }
        if let pending = pendingRefund, let found = current {
            if found.failures == pending.counted, (try? store.update(pending.to.encoded, account: Account.attempts)) != nil {
                pendingRefund = nil
                return try rebasedAttemptsLocked()
            }
            if found.failures != pending.counted { pendingRefund = nil }
        }
        guard var record = current else {
            do {
                try store.add(AttemptRecord.zero.encoded, account: Account.attempts, protection: .standard, context: nil)
            } catch {
                throw Failure.storage
            }
            return .zero
        }
        if record.isFromAnotherBoot {
            record = AttemptRecord.after(failures: record.failures)
            do { try store.update(record.encoded, account: Account.attempts) } catch { throw Failure.storage }
        }
        return record
    }

    /// Grava um slot do PIN. Pre-condicao: o slot nao existe. O registro de custo e
    /// gravado antes e desfeito se o slot falhar, para nunca sobrar um slot sem custo.
    func writePINSlot(rk: SecureBytes, pin: SecureBytes, kdf: KDFParameters, suffix: String) throws {
        guard store.probe(Account.rootByPIN + suffix) == .absent else { throw Failure.storage }
        let saltBytes = try SecureBytes.random(count: VaultFormat.saltLength)
        let salt = saltBytes.withUnsafeBytes { Array($0) }
        let ap = try KeyDerivation.deriveMasterKey(password: pin, salt: salt, parameters: kdf)
        defer { ap.wipe() }

        let inner = try Self.sealInner(rk, ap: ap, salt: salt)
        defer { inner.wipe() }
        // Formato 2: a chave do SE deste slot so desembrulha com a senha derivada do PIN.
        let slot = Self.wrapSlot(suffix)
        let password = Self.devicePassword(ap: ap, salt: salt)
        defer { password.wipe() }
        // Nunca recusa por uma chave que sobrou na etiqueta: com sobra, a chave nova vem com o rotulo, que vai no registro.
        let label = try password.withUnsafeData { try wrapper.createPINKey(slot, password: $0) }
        let blob: Data
        let kdfRecord: Data
        do {
            blob = try password.withUnsafeData { try wrapper.wrap(inner, slot: slot, label: label, password: $0) }
            kdfRecord = try SlotRecord.encode(salt: salt, kdf: kdf, label: label)
        } catch {
            wrapper.deleteKey(slot)
            throw error
        }

        try? store.delete(Account.pinKDF + suffix)
        try? store.delete(Account.pinLength + suffix)
        do {
            // O tamanho vai antes do slot e sai junto se ele falhar: nunca existe um slot
            // de 4 digitos que a tela trate como de 6.
            try store.add(Data([UInt8(pin.count)]), account: Account.pinLength + suffix, protection: .standard, context: nil)
            try store.add(kdfRecord, account: Account.pinKDF + suffix, protection: .standard, context: nil)
            let context = try store.applicationPasswordContext(ap)
            try store.add(blob, account: Account.rootByPIN + suffix, protection: .applicationPassword, context: context)
        } catch {
            try? store.delete(Account.pinKDF + suffix)
            try? store.delete(Account.pinLength + suffix)
            wrapper.deleteKey(slot)
            throw error
        }
    }

    /// So para os testes da migracao: grava um slot no formato 1 (chave do aparelho sem
    /// senha), como as versoes anteriores gravavam.
    func writeLegacyPINSlot(rk: SecureBytes, pin: SecureBytes, kdf: KDFParameters) throws {
        if !wrapper.hasKey(.device) { try wrapper.createKey(.device) }
        let saltBytes = try SecureBytes.random(count: VaultFormat.saltLength)
        let salt = saltBytes.withUnsafeBytes { Array($0) }
        let ap = try KeyDerivation.deriveMasterKey(password: pin, salt: salt, parameters: kdf)
        defer { ap.wipe() }
        let inner = try Self.sealInner(rk, ap: ap, salt: salt)
        defer { inner.wipe() }
        let blob = try wrapper.wrap(inner, slot: .device)
        var kdfRecord = salt
        kdfRecord += kdf.memoryKiB.bigEndianByteArray + kdf.passes.bigEndianByteArray + [kdf.lanes]
        try store.add(Data(kdfRecord), account: Account.pinKDF, protection: .standard, context: nil)
        try store.add(blob, account: Account.rootByPIN, protection: .applicationPassword, context: store.applicationPasswordContext(ap))
        if store.probe(Account.attempts) == .absent {
            try store.add(AttemptRecord.zero.encoded, account: Account.attempts, protection: .standard, context: nil)
        }
    }

    /// O chaveiro trancado antes de a senha de aplicativo ser avaliada (B7).
    private struct PINNotChecked: Error {}

    /// `tidy`: o desbloqueio, com o PIN certo provado, apaga no melhor esforco as chaves da etiqueta que nao sao a deste slot.
    private func readPINSlot(pin: SecureBytes, suffix: String, tidy: Bool = false) throws -> SecureBytes {
        // Antes de qualquer conferencia: o chaveiro que nao le aqui nao diz nada sobre o PIN.
        let stored: Data?
        do { stored = try store.read(Account.pinKDF + suffix, context: nil) } catch { throw PINNotChecked() }
        guard let stored else { throw Failure.storage }
        // Um registro que esta versao nao le (estragado, ou de uma versao mais nova): nada foi conferido, e a tentativa volta
        // (rodada 2, revisao 1, M3). Antes contava a cada PIN, certo ou errado, e o primeiro erro depois podia apagar tudo.
        guard let record = SlotRecord(stored) else { throw PINNotChecked() }
        let version = record.version
        let salt = record.salt
        let ap = try KeyDerivation.deriveMasterKey(password: pin, salt: salt, parameters: record.kdf)
        defer { ap.wipe() }

        let blob: Data?
        do {
            blob = try store.read(Account.rootByPIN + suffix, context: store.applicationPasswordContext(ap))
        } catch StoreError.authenticationFailed {
            throw Failure.wrongPIN(remainingBeforeWipe: nil)
        } catch StoreError.interactionNotAllowed {
            // Duas causas possiveis: a senha de aplicativo recusada, que alguns iOS respondem
            // assim, ou o chaveiro trancado porque o iPhone travou no meio da conferencia. Antes
            // as duas eram PIN errado, e um iPhone travado no meio contava para o apagar (caca de
            // bugs de 25/10/2026, B7). Um item comum, da mesma protecao, lido agora sem senha,
            // separa: se ele le, o chaveiro esta aberto e quem recusou foi a senha, PIN errado
            // como sempre. Se nem ele le, o chaveiro nao decifra nada, com o PIN certo ou errado:
            // nada foi conferido e nada se aprende com a resposta.
            let open: Bool
            do { _ = try store.read(Account.pinKDF + suffix, context: nil); open = true } catch { open = false }
            if open { throw Failure.wrongPIN(remainingBeforeWipe: nil) }
            throw PINNotChecked()
        }
        guard let blob else { throw Failure.notSetUp }
        guard version == 2 else {
            let inner = try wrapper.unwrap(blob, slot: .device, reason: nil)
            defer { inner.wipe() }
            return try Self.openInner(inner, ap: ap, salt: salt)
        }
        let slot = Self.wrapSlot(suffix)
        let password = Self.devicePassword(ap: ap, salt: salt)
        defer { password.wipe() }
        let opened: PINUnwrap
        do {
            // Com rotulo (formato 3), so a chave dele: a sobra na etiqueta nunca e tentada.
            opened = try password.withUnsafeData { try wrapper.unwrapPIN(blob, slot: slot, label: record.label, password: $0) }
        } catch EnclaveError.wrongPassword {
            throw Failure.wrongPIN(remainingBeforeWipe: nil)
        } catch EnclaveError.locked, EnclaveError.keyMissing, EnclaveError.notEvaluated {
            // O hardware nem avaliou a senha: o chaveiro trancado no iOS (B7), a chave do rotulo que nao existe, chaves demais
            // sem nenhuma recusa, a credencial que nao entrou. Nada foi conferido, e a tentativa volta (rodada 2, revisao 1, M3).
            throw PINNotChecked()
        }
        defer { opened.secret.wipe() }
        let rk = try Self.openInner(opened.secret, ap: ap, salt: salt)
        guard tidy else { return rk }
        if let label = record.label {
            // O PIN certo abriu este slot pela chave do rotulo: as outras da etiqueta sao lixo (neste build, so conferidas).
            wrapper.discardKeys(slot, keeping: label)
        } else if opened.candidates > 1, let opener = opened.label, !wrapper.discardKeys(slot, keeping: opener) {
            // Duas ou mais chaves na etiqueta de um slot sem rotulo (o build 21, revisao 3, MEDIO-4): a que abriu e a do
            // cofre. O registro passa a guardar o rotulo dela (formato 3), sem trocar chave nem embrulho, e a busca deixa de
            // provar as outras. Antes, a prova de que a busca pelo rotulo acha e abre esta chave neste iPhone: sem ela, o
            // registro fica como estava (o formato 2 continua abrindo pela etiqueta). A gravacao e no lugar (`update`): se
            // falhar, o registro fica como estava e a proxima abertura prova de novo.
            let byLabel = try? password.withUnsafeData { try wrapper.unwrapPIN(blob, slot: slot, label: opener, password: $0) }
            let proven = byLabel.map { Hash.constantTimeEqual($0.secret, opened.secret) } ?? false
            byLabel?.secret.wipe()
            if proven, let labeled = try? SlotRecord.encode(salt: salt, kdf: record.kdf, label: opener) {
                try? store.update(labeled, account: Account.pinKDF + suffix)
            }
        }
        return rk
    }

    static func innerKey(ap: SecureBytes, salt: [UInt8]) -> SymmetricKey {
        let material = ap.withUnsafeBytes { SymmetricKey(data: $0) }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: salt, info: Inner.info, outputByteCount: 32)
    }

    static func sealInner(_ rk: SecureBytes, ap: SecureBytes, salt: [UInt8]) throws -> SecureBytes {
        let key = innerKey(ap: ap, salt: salt)
        let box = try rk.withUnsafeData { try ChaChaPoly.seal($0, using: key, authenticating: Inner.info) }
        let out = SecureBytes(capacity: Inner.length)
        out.append(Inner.version)
        box.combined.withUnsafeBytes { out.append(contentsOf: $0.bindMemory(to: UInt8.self)) }
        return out
    }

    /// Falha de autenticacao na camada interna e PIN errado: o chaveiro deixou passar
    /// (senha de aplicativo so como regra de acesso), mas a chave do PIN nao confere.
    static func openInner(_ inner: SecureBytes, ap: SecureBytes, salt: [UInt8]) throws -> SecureBytes {
        guard inner.count == Inner.length else { throw Failure.storage }
        let key = innerKey(ap: ap, salt: salt)
        let parsed: (version: UInt8, box: ChaChaPoly.SealedBox)? = inner.withUnsafeBytes { raw in
            guard let box = try? ChaChaPoly.SealedBox(combined: Data(raw[1...])) else { return nil }
            return (raw[0], box)
        }
        guard let parsed, parsed.version == Inner.version else { throw Failure.storage }
        var plain: Data
        do {
            plain = try ChaChaPoly.open(parsed.box, using: key, authenticating: Inner.info)
        } catch {
            throw Failure.wrongPIN(remainingBeforeWipe: nil)
        }
        let rk = SecureBytes(capacity: 32)
        plain.withUnsafeMutableBytes { raw in
            rk.append(contentsOf: raw.bindMemory(to: UInt8.self).withMemoryRebound(to: UInt8.self) { UnsafeBufferPointer($0) })
            if let base = raw.baseAddress { memset_s(base, raw.count, 0, raw.count) }
        }
        return rk
    }

    /// A forma do PIN (4 ou 6 digitos), sem deixar copia deles para tras.
    public static func isWellFormed(_ pin: SecureBytes) -> Bool {
        var digits = pin.withUnsafeBytes { raw in raw.map { $0 &- 0x30 } }
        defer { digits.withUnsafeMutableBytes { if let base = $0.baseAddress { memset_s(base, $0.count, 0, $0.count) } } }
        return PINPolicy.isWellFormed(digits)
    }

    /// AP = Argon2id(PIN, 256 MiB, p=2, t ate cerca de 0,8 s). E o custo que o
    /// atacante com execucao de codigo no aparelho paga a cada chute: sem ele, 10^6
    /// PINs sairiam em horas.
    public static func calibratedPINParameters() -> KDFParameters {
        let memory: UInt32 = 256 * 1024
        let lanes: UInt8 = 2
        for passes: UInt32 in [4, 3, 2] {
            let estimate = KDFCalibration.estimatedSeconds(for: KDFParameters(memoryKiB: memory, passes: passes, lanes: lanes))
            if estimate <= 0.8 { return KDFParameters(memoryKiB: memory, passes: passes, lanes: lanes) }
        }
        return KDFParameters(memoryKiB: memory, passes: 2, lanes: lanes)
    }
}

// MARK: - Modo reforcado

/// Cabecalho do rk.and, em claro e autenticado como AAD da camada interna (docs/seguranca.md
/// §2.6).
///
/// Formato 4: versao (1) | digitos (1) | chave do PIN (1: 0 = a, 1 = b) | camadas (1) | sal
/// (16) | memoria (4) | passadas (4) | faixas (1) = 29 bytes. As camadas dizem a politica: 1 so
/// a `kand.bio` (`.lock`), 2 so a `kand.qualquer` (`.continue`), 3 as duas (`.wait`).
///
/// Formato 3 (28 bytes, sem o byte das camadas): o de antes das politicas, so a `kand.bio`.
/// Lido como `.lock`, com o AAD dele, e nunca mais gravado.
struct HardenedHeader: Equatable {
    static let version: UInt8 = 4
    static let length = 29
    static let aadInfo = Array("escalibur-wallet/v4/rk.and".utf8)
    /// Formato 5 (revisoes do cofre de 30/11/2026): o 4 com o rotulo da chave do PIN, quando a etiqueta dela tem outra
    /// chave que o iOS nao deixou apagar. O 4 seguido de tamanho do rotulo (1) e rotulo. So e gravado com sobra.
    static let labeledVersion: UInt8 = 5
    static let labeledAADInfo = Array("escalibur-wallet/v5/rk.and".utf8)
    static let legacyVersion: UInt8 = 3
    static let legacyLength = 28
    static let legacyAADInfo = Array("escalibur-wallet/v3/rk.and".utf8)
    static let passwordInfo = Data("escalibur-wallet/v3/kand.senha".utf8)
    static let innerInfo = Data("escalibur-wallet/v3/rk.and.interna".utf8)

    var version: UInt8
    var pinLength: UInt8
    var pinKey: WrapSlot
    var faceChange: RootKeyVault.HardenedFaceChange
    var salt: [UInt8]
    var kdf: KDFParameters
    /// O rotulo da chave do PIN (formato 5); nil, achada pela etiqueta.
    var label: Data?

    var byteCount: Int {
        switch version {
        case Self.legacyVersion: return Self.legacyLength
        case Self.labeledVersion: return Self.length + 1 + (label?.count ?? 0)
        default: return Self.length
        }
    }

    var encoded: [UInt8] {
        let key: UInt8 = pinKey == .hardenedPINA ? 0 : 1
        let cost = kdf.memoryKiB.bigEndianByteArray + kdf.passes.bigEndianByteArray + [kdf.lanes]
        if version == Self.legacyVersion { return [version, pinLength, key] + salt + cost }
        let base = [version, pinLength, key, faceChange.layerCode] + salt + cost
        guard version == Self.labeledVersion, let label else { return base }
        return base + [UInt8(label.count)] + [UInt8](label)
    }

    var aad: Data {
        let info: [UInt8]
        switch version {
        case Self.legacyVersion: info = Self.legacyAADInfo
        case Self.labeledVersion: info = Self.labeledAADInfo
        default: info = Self.aadInfo
        }
        return Data(info + encoded)
    }

    /// Um cabecalho novo: no formato 4, ou no 5 com o rotulo.
    init(pinLength: UInt8, pinKey: WrapSlot, faceChange: RootKeyVault.HardenedFaceChange, salt: [UInt8], kdf: KDFParameters, label: Data? = nil) {
        self.version = label == nil ? Self.version : Self.labeledVersion
        self.pinLength = pinLength
        self.pinKey = pinKey
        self.faceChange = faceChange
        self.salt = salt
        self.kdf = kdf
        self.label = label
    }

    /// Le o formato 5, o 4 ou o 3. Camadas fora de {1, 2, 3}: nil.
    init?(_ bytes: [UInt8]) {
        guard let first = bytes.first, first == Self.version || first == Self.legacyVersion || first == Self.labeledVersion else { return nil }
        let legacy = first == Self.legacyVersion
        guard bytes.count >= (legacy ? Self.legacyLength : Self.length),
              PINPolicy.lengths.contains(Int(bytes[1])), bytes[2] <= 1 else { return nil }
        if first == Self.labeledVersion {
            let size = Int(bytes[Self.length])
            guard (1...RootKeyVault.SlotFormat.maxLabel).contains(size), bytes.count >= Self.length + 1 + size else { return nil }
            label = Data(bytes[(Self.length + 1)..<(Self.length + 1 + size)])
        } else {
            label = nil
        }
        let policy: RootKeyVault.HardenedFaceChange
        if legacy {
            policy = .lock
        } else {
            guard let parsed = RootKeyVault.HardenedFaceChange(layerCode: bytes[3]) else { return nil }
            policy = parsed
        }
        let start = legacy ? 3 : 4
        version = first
        pinLength = bytes[1]
        pinKey = bytes[2] == 0 ? .hardenedPINA : .hardenedPINB
        faceChange = policy
        salt = Array(bytes[start..<start + 16])
        let memory = bytes[start + 16..<start + 20].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let passes = bytes[start + 20..<start + 24].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        kdf = KDFParameters(memoryKiB: memory, passes: passes, lanes: bytes[start + 24])
    }
}

/// O rk.and inteiro: o cabecalho e, para cada camada de fora da politica, o mesmo miolo
/// (`ECIES_{kand.pin}(0x01 ‖ ChaChaPoly(K_int, RK))`) embrulhado pela chave dela.
///
/// Formato 4: cada camada presente, na ordem `kand.bio`, `kand.qualquer`, como tamanho (2,
/// big-endian) ‖ ECIES. Camadas que nao batem com o corpo (sobra, falta, tamanho zero): o
/// registro nao e este. Formato 3: so o ECIES da `kand.bio`, sem tamanho.
struct HardenedRecord: Equatable {
    var header: HardenedHeader
    var layers: [WrapSlot: Data]

    var encoded: Data {
        var out = Data(header.encoded)
        if header.version == HardenedHeader.legacyVersion {
            out.append(layers[.hardenedBiometry] ?? Data())
            return out
        }
        for slot in header.faceChange.layers {
            let blob = layers[slot] ?? Data()
            out.append(contentsOf: UInt16(clamping: blob.count).bigEndianByteArray)
            out.append(blob)
        }
        return out
    }

    static func parse(_ data: Data) throws -> HardenedRecord {
        let bytes = [UInt8](data)
        guard let header = HardenedHeader(bytes) else { throw RootKeyVault.Failure.storage }
        var rest = bytes[header.byteCount...]
        if header.version == HardenedHeader.legacyVersion {
            guard !rest.isEmpty else { throw RootKeyVault.Failure.storage }
            return HardenedRecord(header: header, layers: [.hardenedBiometry: Data(rest)])
        }
        var layers: [WrapSlot: Data] = [:]
        for slot in header.faceChange.layers {
            guard rest.count >= 2 else { throw RootKeyVault.Failure.storage }
            let size = Int(rest[rest.startIndex]) << 8 | Int(rest[rest.startIndex + 1])
            rest = rest.dropFirst(2)
            guard size > 0, rest.count >= size else { throw RootKeyVault.Failure.storage }
            layers[slot] = Data(rest.prefix(size))
            rest = rest.dropFirst(size)
        }
        guard rest.isEmpty else { throw RootKeyVault.Failure.storage }
        return HardenedRecord(header: header, layers: layers)
    }
}

/// A espera do `.wait` (`and.espera`): o prazo (`HoldRecord`, 25 bytes) e o hash do cadastro
/// de rostos que a comecou. Vencida, so realinha a vigia para esse mesmo cadastro: um rosto
/// cadastrado depois do prazo, sem o app aberto no meio, comeca outra espera em vez de passar
/// pela que ja venceu.
struct HardenedHold: Equatable {
    var hold: HoldRecord
    var state: Data

    var encoded: Data { hold.encoded + state }
    var remaining: TimeInterval { hold.remaining() }

    init(hold: HoldRecord, state: Data) {
        self.hold = hold
        self.state = state
    }

    init?(_ data: Data) {
        guard data.count >= 25, let hold = HoldRecord(Data(data.prefix(25))) else { return nil }
        self.hold = hold
        self.state = Data(data.dropFirst(25))
    }
}

extension RootKeyVault {
    public enum SecurityMode: Sendable, Equatable { case normal, hardened, unknown }

    /// O Face ID visto pelo modo reforcado. So `notEnrolled` e terminal, e so na `.lock`; o
    /// resto volta.
    public enum BiometryStatus: Sendable, Equatable { case ready, lockedOut, notEnrolled, unavailable }

    /// O que o modo reforcado faz quando o cadastro de rostos muda, escolhido pelo dono em
    /// "Quando o Face ID mudar" (docs/seguranca.md §2.6). Contra quem nao sabe o codigo do
    /// iPhone as tres valem igual: cadastrar um rosto pede o codigo.
    public enum HardenedFaceChange: Sendable, Equatable, CaseIterable {
        /// Continuar normal, o padrao: a camada de fora e so a `kand.qualquer`
        /// (`.biometryAny`), e um rosto novo abre tudo com o PIN, na hora. Quem sabe o PIN e
        /// o codigo do iPhone cadastra o proprio rosto e leva tudo.
        case `continue`
        /// Esperar 24 horas: a `kand.qualquer` abre, e a vigia `kand.bio`
        /// (`.biometryCurrentSet`), testada na mesma sessao do rosto, diz se o cadastro
        /// mudou. Mudou: o app abre e mostra o saldo, e o resto espera 24 horas.
        case wait
        /// Bloquear as carteiras: so a `kand.bio`, o comportamento de antes das politicas. Um
        /// rosto novo fecha o cofre de vez, e so as palavras trazem de volta.
        case lock

        /// As camadas de fora, na ordem do corpo do rk.and.
        var layers: [WrapSlot] {
            switch self {
            case .continue: return [.hardenedBiometryAny]
            case .wait: return [.hardenedBiometry, .hardenedBiometryAny]
            case .lock: return [.hardenedBiometry]
            }
        }

        /// A chave que o Face ID da chamada abre.
        var faceKey: WrapSlot { self == .lock ? .hardenedBiometry : .hardenedBiometryAny }

        var layerCode: UInt8 {
            switch self {
            case .lock: return 1
            case .continue: return 2
            case .wait: return 3
            }
        }

        init?(layerCode: UInt8) {
            switch layerCode {
            case 1: self = .lock
            case 2: self = .continue
            case 3: self = .wait
            default: return nil
            }
        }
    }

    /// Para que o cofre reforcado e aberto. Na espera do `.wait`, so abrir o app passa: o
    /// saldo aparece, e o resto espera.
    public enum HardenedUse: Sendable { case openApp, operation }

    /// Todas as chaves do modo reforcado.
    static let hardenedKeys: [WrapSlot] = [.hardenedBiometry, .hardenedBiometryAny, .hardenedPINA, .hardenedPINB]

    static func systemBiometryStatus() -> BiometryStatus {
        #if !canImport(LocalAuthentication)
        switch KeyPlatform.current.biometry() {
        case .ready: return .ready
        case .lockedOut: return .lockedOut
        case .notEnrolled: return .notEnrolled
        case .unavailable: return .unavailable
        }
        #else
        let context = LAContext()
        defer { context.invalidate() }
        var error: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) { return .ready }
        guard let error, error.domain == LAError.errorDomain else { return .ready }
        switch LAError.Code(rawValue: error.code) {
        case .biometryLockout?: return .lockedOut
        case .biometryNotEnrolled?: return .notEnrolled
        case .biometryNotAvailable?: return .unavailable
        default: return .ready  // o SEP decide; nada e recusado nem apagado por duvida
        }
        #endif
    }

    /// Reforcado so com o rk.and presente e nenhum slot do PIN: o commit de ligar e
    /// apagar o rk.pin. Com os dois, a transicao nao terminou e o modo normal manda.
    public var securityMode: SecurityMode {
        let probes = [Account.rootHardened, Account.rootByPIN, Account.rootByPIN + Account.pendingSuffix].map(store.probe)
        if probes.contains(.unknown) { return .unknown }
        return probes[0] == .present && probes[1] == .absent && probes[2] == .absent ? .hardened : .normal
    }

    /// Sobrou alguma coisa de uma instalacao (slot, chave do SE)? Para a limpeza de
    /// reinstalacao, sem o app conhecer nomes de conta.
    ///
    /// Uma chave do PIN sem nenhum `rk.*` nao conta (revisao 2, B5; revisao 3, BAIXO-3): e lixo inerte (o embrulho dela saiu,
    /// e a senha dela vem de um PIN que so o dono sabe), o cadastro seguinte nunca e bloqueado por ela, e o iOS pode nao
    /// deixar apaga-la. Antes ela fazia a limpeza da reinstalacao repetir o apagar tudo a cada abertura, sem fim.
    public var hasResidue: Bool {
        Self.rootAccounts.map(store.probe).contains { $0 != .absent }
            || WrapSlot.allCases.contains { !$0.usesPassword && wrapper.probeKey($0) != .absent }
    }

    /// A politica do modo reforcado, do cabecalho do rk.and. Nil fora do reforcado ou com o
    /// cabecalho ilegivel. So le.
    public var hardenedFaceChange: HardenedFaceChange? {
        guard securityMode == .hardened, let record = try? readHardened() else { return nil }
        return record.header.faceChange
    }

    /// Quanto falta da espera do `.wait`, para a tela avisar antes do teclado. Zero sem espera
    /// e fora do reforcado; chaveiro mudo ou registro ilegivel, a espera cheia, nunca zero. So
    /// le.
    public var hardenedHoldRemaining: TimeInterval {
        switch securityMode {
        case .normal: return 0
        case .unknown: return PINPolicy.biometryLossHold
        case .hardened: break
        }
        if let policy = hardenedFaceChange, policy != .wait { return 0 }
        switch store.probe(Account.hardenedHold) {
        case .absent: return 0
        case .unknown: return PINPolicy.biometryLossHold
        case .present:
            guard let data = try? store.read(Account.hardenedHold, context: nil), let hold = HardenedHold(data) else {
                return PINPolicy.biometryLossHold
            }
            return hold.remaining
        }
    }

    /// O que abre o cofre pode comecar agora? Na espera do `.wait`, recusa antes do teclado.
    /// O cofre confere de novo em `unlockHardened`.
    public func checkHardenedAllowed() throws {
        let hold = hardenedHoldRemaining
        guard hold <= 0 else { throw Failure.biometryHold(seconds: hold) }
    }

    /// A senha de aplicativo da chave do PIN do modo reforcado. Como `devicePassword`, sai
    /// em buffer seguro, que quem chama zera.
    static func hardenedPassword(ap: SecureBytes, salt: [UInt8]) -> SecureBytes {
        let material = ap.withUnsafeBytes { SymmetricKey(data: $0) }
        return secure(HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: salt, info: HardenedHeader.passwordInfo, outputByteCount: 32))
    }

    static func sealHardenedInner(_ rk: SecureBytes, ap: SecureBytes, header: HardenedHeader) throws -> SecureBytes {
        let material = ap.withUnsafeBytes { SymmetricKey(data: $0) }
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: header.salt, info: HardenedHeader.innerInfo, outputByteCount: 32)
        let box = try rk.withUnsafeData { try ChaChaPoly.seal($0, using: key, authenticating: header.aad) }
        let out = SecureBytes(capacity: Inner.length)
        out.append(Inner.version)
        box.combined.withUnsafeBytes { out.append(contentsOf: $0.bindMemory(to: UInt8.self)) }
        return out
    }

    static func openHardenedInner(_ inner: SecureBytes, ap: SecureBytes, header: HardenedHeader) throws -> SecureBytes {
        guard inner.count == Inner.length else { throw Failure.storage }
        let material = ap.withUnsafeBytes { SymmetricKey(data: $0) }
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: header.salt, info: HardenedHeader.innerInfo, outputByteCount: 32)
        let parsed: (UInt8, ChaChaPoly.SealedBox)? = inner.withUnsafeBytes { raw in
            guard let box = try? ChaChaPoly.SealedBox(combined: Data(raw[1...])) else { return nil }
            return (raw[0], box)
        }
        guard let parsed, parsed.0 == Inner.version else { throw Failure.storage }
        var plain: Data
        do { plain = try ChaChaPoly.open(parsed.1, using: key, authenticating: header.aad) } catch { throw Failure.wrongPIN(remainingBeforeWipe: nil) }
        let rk = SecureBytes(capacity: 32)
        plain.withUnsafeMutableBytes { raw in
            rk.append(contentsOf: UnsafeBufferPointer(raw.bindMemory(to: UInt8.self)))
            if let base = raw.baseAddress { memset_s(base, raw.count, 0, raw.count) }
        }
        return rk
    }

    func readHardened() throws -> HardenedRecord {
        let data: Data?
        do { data = try store.read(Account.rootHardened, context: nil) } catch { throw Failure.storage }
        guard let data else { throw Failure.notHardened }
        return try HardenedRecord.parse(data)
    }

    // MARK: Abrir

    /// PIN e rosto, os dois pela criptografia. Uma chamada = uma tentativa = um Face ID = um
    /// PIN avaliado. O contador sobe antes do rosto e so zera com a RK aberta.
    ///
    /// `use` diz para que: so `AppSession.unlock` passa `.openApp`, o unico uso que a espera
    /// do `.wait` deixa passar. Na espera, o resto recusa antes do rosto e sem contar.
    public func unlockHardened(pin: SecureBytes, reason: String, use: HardenedUse = .operation) throws -> SecureBytes {
        lock.lock(); defer { lock.unlock() }
        return try openHardenedLocked(pin: pin, reason: reason, use: use).rk
    }

    // MARK: O rosto antes do PIN

    /// O Face ID ja confirmado, a espera do PIN (pedido do dono, 01/11/2026: no Super Security o
    /// rosto vem antes do PIN, ao abrir o app, enviar e ver as palavras). So este identificador sai
    /// do cofre: o miolo fica aqui dentro, vale para uma tentativa de PIN e vence em 2 minutos ou
    /// quando o app trava. Cada PIN avaliado continua pedindo um rosto novo.
    public struct HardenedFacePass: Sendable, Equatable {
        let id: UUID
    }

    private struct PendingFace {
        let id: UUID
        let record: HardenedRecord
        let middle: SecureBytes
        let watch: WatchVerdict?
        let hold: HardenedHold?
        let use: HardenedUse
        /// O cadastro de rostos na hora do rosto: mudou ate o PIN, o rosto nao vale.
        let state: Data?
        /// Em `PINPolicy.uptime`, que conta o tempo com o aparelho dormindo.
        let expires: TimeInterval
    }

    static let facePassLifetime: TimeInterval = 120

    /// O primeiro passo: o Face ID agora. Recusa antes do rosto o que o PIN tambem recusaria sem
    /// contar (a espera do `.wait`, as tentativas erradas em espera, o rosto indisponivel). O
    /// rosto que nao confirma nao conta tentativa, como na abertura de uma chamada so.
    public func hardenedFace(reason: String, use: HardenedUse = .operation) throws -> HardenedFacePass {
        lock.lock(); defer { lock.unlock() }
        discardFace()
        let epoch = currentFaceEpoch()
        let (record, hold) = try hardenedPrepareLocked(use: use)
        let waiting = try rebasedAttemptsLocked().remaining()
        guard waiting <= 0 else { throw Failure.throttled(seconds: waiting) }
        let state = hardenedDomainState()
        let (middle, watch) = try openHardenedFaceLocked(record, reason: reason)
        let id = UUID()
        let face = PendingFace(id: id, record: record, middle: middle, watch: watch, hold: hold, use: use, state: state,
                               expires: PINPolicy.uptime + Self.facePassLifetime)
        // Descartado enquanto o Face ID estava na tela: o rosto nao fica valendo.
        guard keepFace(face, ifEpoch: epoch) else {
            middle.wipe()
            throw Failure.cancelled
        }
        // Vencido, o miolo sai da memoria sozinho, sem esperar alguem tentar usar o rosto
        // (revisao de seguranca de 01/11/2026).
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.facePassLifetime) { [weak self] in
            self?.dropFace(id: id)
        }
        return HardenedFacePass(id: id)
    }

    /// O segundo passo: o PIN, com o rosto de `pass`. Conta a tentativa como a abertura de uma
    /// chamada so. O rosto vale para este PIN, certo ou errado: o proximo pede outro. Vencido, de
    /// outra vez ou ja usado, pede o rosto de novo (`biometryNotConfirmed`), sem contar.
    public func unlockHardened(pin: SecureBytes, face pass: HardenedFacePass, use: HardenedUse) throws -> SecureBytes {
        lock.lock(); defer { lock.unlock() }
        return try unlockHardenedFaceLocked(pin: pin, face: pass, use: use)
    }

    private func unlockHardenedFaceLocked(pin: SecureBytes, face pass: HardenedFacePass, use: HardenedUse) throws -> SecureBytes {
        guard let face = takeFace(id: pass.id) else { throw Failure.biometryNotConfirmed(remainingBeforeWipe: nil) }
        // Vencido, para outro uso (o rosto de abrir o app nao assina) ou com o cadastro de rostos
        // trocado depois do rosto: pede o rosto de novo, sem contar (revisao de seguranca de 01/11/2026).
        guard PINPolicy.uptime <= face.expires, face.use == use, hardenedDomainState() == face.state else {
            face.middle.wipe()
            throw Failure.biometryNotConfirmed(remainingBeforeWipe: nil)
        }
        do {
            return try finishHardenedLocked(record: face.record, hold: face.hold, use: face.use, pin: pin) {
                HardenedOpening(rk: try self.openHardenedMiddle(face.middle, header: face.record.header, pin: pin),
                                middle: face.middle, watch: face.watch)
            }.rk
        } catch {
            face.middle.wipe()
            throw error
        }
    }

    /// O app travou, foi para o fundo ou o dono desistiu do PIN: o rosto ja confirmado nao vale mais, e
    /// o que ainda esta na tela tambem nao. Nao espera a trava do cofre (ver `faceLock`).
    public func discardHardenedFace() {
        discardFace()
    }

    /// Com ou sem `lock`, nunca com `faceLock`.
    private func discardFace() {
        faceLock.lock(); defer { faceLock.unlock() }
        faceEpoch &+= 1
        pendingFace?.middle.wipe()
        pendingFace = nil
        calculatorNotice = nil
    }

    private func currentFaceEpoch() -> UInt64 {
        faceLock.lock(); defer { faceLock.unlock() }
        return faceEpoch
    }

    /// Guarda o rosto se nada o descartou desde `epoch`.
    private func keepFace(_ face: PendingFace, ifEpoch epoch: UInt64) -> Bool {
        faceLock.lock(); defer { faceLock.unlock() }
        guard faceEpoch == epoch else { return false }
        pendingFace = face
        return true
    }

    /// Tira o rosto `id` para o PIN: ele vale uma vez.
    private func takeFace(id: UUID) -> PendingFace? {
        faceLock.lock(); defer { faceLock.unlock() }
        guard let face = pendingFace, face.id == id else { return nil }
        pendingFace = nil
        return face
    }

    /// O rosto `id` venceu: o miolo sai da memoria.
    private func dropFace(id: UUID) {
        faceLock.lock(); defer { faceLock.unlock() }
        guard pendingFace?.id == id else { return }
        pendingFace?.middle.wipe()
        pendingFace = nil
    }

    /// O que vem antes do rosto e do PIN, e nao conta nada: o modo, o registro, a espera do `.wait`
    /// (que so deixa abrir o app) e o rosto e as chaves utilizaveis agora.
    private func hardenedPrepareLocked(use: HardenedUse) throws -> (HardenedRecord, HardenedHold?) {
        switch securityMode {
        case .unknown: throw Failure.storage
        case .normal: throw Failure.notHardened
        case .hardened: break
        }
        sweepHardenedLocked()
        let record = try readHardened()
        var hold: HardenedHold?
        if record.header.faceChange == .wait { hold = try hardenedHoldLocked() }
        if let hold, hold.remaining > 0, use == .operation { throw Failure.biometryHold(seconds: hold.remaining) }
        try hardenedPreflight(record)
        return (record, hold)
    }

    /// A RK aberta e se o cadastro de rostos e o que o reforcado conhece: na `.lock`, a
    /// `kand.bio` abriu; na `.wait`, a vigia disse "o mesmo" (ou a espera foi cumprida e a
    /// vigia realinhada); na `.continue`, o hash e o gravado quando a politica passou a valer.
    private func openHardenedLocked(pin: SecureBytes, reason: String, use: HardenedUse, wipes: Bool = true) throws -> (rk: SecureBytes, sameEnrollment: Bool) {
        discardFace()
        let (record, hold) = try hardenedPrepareLocked(use: use)
        // Tamanho nao e segredo; PIN fora de forma nunca gasta tentativa nem pede o rosto.
        guard Self.isWellFormed(pin), pin.count == Int(record.header.pinLength) else { throw Failure.malformedPIN }
        return try finishHardenedLocked(record: record, hold: hold, use: use, pin: pin, wipes: wipes) {
            try self.openHardenedRecord(record, pin: pin, reason: reason)
        }
    }

    /// A tentativa: conta antes de abrir, devolve o que nao chegou a avaliar o PIN, e com a RK
    /// aberta zera o contador e acerta a vigia. `open` faz o rosto e o PIN (uma chamada so) ou
    /// so o PIN (o rosto ja passou em `hardenedFace`). `wipes` falso: a calculadora, que nunca
    /// apaga.
    private func finishHardenedLocked(record: HardenedRecord, hold: HardenedHold?, use: HardenedUse, pin: SecureBytes, wipes: Bool = true,
                                      open: () throws -> HardenedOpening) throws -> (rk: SecureBytes, sameEnrollment: Bool) {
        let policy = record.header.faceChange
        guard Self.isWellFormed(pin), pin.count == Int(record.header.pinLength) else { throw Failure.malformedPIN }
        let attempts = try rebasedAttemptsLocked()
        let waiting = attempts.remaining()
        guard waiting <= 0 else { throw Failure.throttled(seconds: waiting) }
        let next = AttemptRecord.after(failures: attempts.failures + 1)
        do { try store.update(next.encoded, account: Account.attempts) } catch { throw Failure.storage }

        let opened: HardenedOpening
        do {
            opened = try open()
        } catch let failure as Failure {
            switch failure {
            case .wrongPIN:
                let threshold = wipes ? activeWipeThreshold : nil
                if let threshold, next.failures >= threshold {
                    guard wipeAllLocked() else { throw Failure.storage }
                    throw Failure.wiped
                }
                throw Failure.wrongPIN(remainingBeforeWipe: threshold.map { $0 - next.failures })
            case .biometryNotConfirmed:
                // O rosto (ou a digital) que nao confirmou nao conta tentativa nem leva ao apagar
                // (decisao do dono, 25/10/2026): o PIN nem foi avaliado, entao nada foi chutado, e
                // o sistema tambem cancela sozinho (ligacao, tela apagada, app no fundo). O
                // proprio aparelho limita as falhas do rosto. O contador volta ao de antes.
                refundAttemptLocked(to: attempts, counted: next)
                throw Failure.biometryNotConfirmed(remainingBeforeWipe: nil)
            case .hardenedFaceKeyFailed:
                // Nenhum rosto foi recusado e o PIN nem foi avaliado: o contador volta ao de antes.
                refundAttemptLocked(to: attempts, counted: next)
                throw failure
            default:
                throw failure
            }
        } catch is PINNotChecked {
            // O hardware do PIN nem avaliou a senha (o celular bloqueou no meio): nada foi chutado.
            refundAttemptLocked(to: attempts, counted: next)
            throw Failure.storage
        }
        defer { opened.middle.wipe() }
        try? store.update(AttemptRecord.zero.encoded, account: Account.attempts)
        // O dono provou o PIN: um "Esqueci o PIN" pedido antes perde a validade.
        try? store.delete(Account.forgotPIN)
        recordPINThisBoot()
        // O AAD provou o cabecalho: so agora a varredura pode apagar o que ele diz que sobra.
        sweepHardenedKeysLocked(record.header)
        switch policy {
        case .lock:
            refreshHardenedState()
            return (opened.rk, true)
        case .continue:
            return (opened.rk, hardenedStateMatches)
        case .wait:
            do {
                return (opened.rk, try settleWatchLocked(record, opened: opened, hold: hold, use: use))
            } catch {
                opened.rk.wipe()
                throw error
            }
        }
    }

    /// O que nao depende do PIN nem gasta tentativa: o Face ID utilizavel agora e as chaves
    /// do SE que a chamada usa presentes. A vigia do `.wait` nao entra: ausente, e o que ela
    /// tem a dizer.
    private func hardenedPreflight(_ record: HardenedRecord) throws {
        let policy = record.header.faceChange
        switch hardenedBiometryStatus() {
        case .lockedOut: throw Failure.biometryLockedOut
        case .unavailable: throw Failure.biometryUnavailable
        // Sem rosto cadastrado: com a trava, a kand.bio ja morreu; nas outras, a
        // kand.qualquer volta a abrir com um rosto cadastrado de novo.
        case .notEnrolled: throw policy == .lock ? Failure.hardenedSlotLost : Failure.biometryNotEnrolled
        case .ready: break
        }
        for state in [wrapper.probeKey(policy.faceKey), hardenedPINKeyState(record.header)] {
            switch state {
            case .present: continue
            case .absent: throw Failure.hardenedSlotLost
            case .unknown: throw Failure.storage
            }
        }
    }

    /// A chave do PIN do cabecalho. Com rotulo, "ausente" so com a etiqueta inteira vazia: a busca pelo rotulo que nao acha
    /// (uma que deixou de filtrar numa atualizacao do iOS, por exemplo) nunca conclui "cofre perdido", que libera o apagar pela
    /// tela de bloqueio sem as 24 horas (rodada 2, revisao 3, BAIXO-5). O rotulo que nao acha com chaves na etiqueta: nao se sabe.
    private func hardenedPINKeyState(_ header: HardenedHeader) -> ItemState {
        let byLabel = wrapper.probeKey(header.pinKey, label: header.label)
        guard byLabel == .absent, header.label != nil else { return byLabel }
        return wrapper.probeKey(header.pinKey) == .absent ? .absent : .unknown
    }

    /// O que sai de uma abertura: a RK e o miolo, os dois zerados por quem chama, e o que a
    /// vigia do `.wait` viu.
    struct HardenedOpening {
        let rk: SecureBytes
        let middle: SecureBytes
        let watch: WatchVerdict?
    }

    /// A vigia, depois de conferida contra o miolo: abriu o mesmo, a chave nao existe mais, ou
    /// nao se sabe.
    enum WatchVerdict: Equatable { case same, gone, unknown }

    /// rosto (SEP) -> Argon2id -> SE com a senha do PIN -> ChaChaPoly com AAD. Na `.wait`, a
    /// vigia na mesma sessao do rosto, sem segundo Face ID; um miolo diferente nela e um
    /// registro que nao e o gravado. Nao conta nem grava: quem chama decide. Privado: nada
    /// fora do cofre abre "o rosto ja passou".
    private func openHardenedRecord(_ record: HardenedRecord, pin: SecureBytes, reason: String) throws -> HardenedOpening {
        let (middle, watch) = try openHardenedFaceLocked(record, reason: reason)
        do {
            return HardenedOpening(rk: try openHardenedMiddle(middle, header: record.header, pin: pin), middle: middle, watch: watch)
        } catch {
            middle.wipe()
            throw error
        }
    }

    /// So o rosto: a camada de fora aberta pelo Face ID e, na `.wait`, a vigia na mesma sessao.
    /// Devolve o miolo, que so a chave do PIN abre, e o que a vigia viu.
    private func openHardenedFaceLocked(_ record: HardenedRecord, reason: String) throws -> (SecureBytes, WatchVerdict?) {
        let header = record.header
        let face = header.faceChange.faceKey
        guard let outer = record.layers[face] else { throw Failure.storage }
        let middle: SecureBytes
        var seen: WatchResult?
        do {
            if header.faceChange == .wait, let watch = record.layers[.hardenedBiometry] {
                let pair = try wrapper.unwrap(outer, slot: face, reason: reason, watching: watch, with: .hardenedBiometry)
                middle = pair.0
                seen = pair.1
            } else {
                middle = try wrapper.unwrap(outer, slot: face, reason: reason)
            }
        } catch EnclaveError.failed {
            // O SE recusou por um erro que nao vem do Face ID (nenhum rosto foi recusado): nao
            // conta. A chave que nao existe mais e o cofre perdido.
            if wrapper.probeKey(face) == .absent { throw Failure.hardenedSlotLost }
            throw Failure.hardenedFaceKeyFailed
        } catch {
            // Perdido so com prova: a chave do rosto que o SE ja nao tem. O hash do cadastro
            // diferente com a chave presente pode ser so deriva do sistema e conta como o
            // rosto que nao confirmou (revisao do modo reforcado, M6).
            if wrapper.probeKey(face) == .absent { throw Failure.hardenedSlotLost }
            throw Failure.biometryNotConfirmed(remainingBeforeWipe: nil)
        }
        switch seen {
        case .opened(let other)?:
            let equal = Hash.constantTimeEqual(other, middle)
            other.wipe()
            guard equal else {
                middle.wipe()
                throw Failure.storage
            }
            return (middle, .same)
        case .gone?: return (middle, .gone)
        case .unknown?: return (middle, .unknown)
        case nil: return (middle, nil)
        }
    }

    private func openHardenedMiddle(_ middle: SecureBytes, header: HardenedHeader, pin: SecureBytes) throws -> SecureBytes {
        let ap: SecureBytes
        do { ap = try KeyDerivation.deriveMasterKey(password: pin, salt: header.salt, parameters: header.kdf) } catch { throw Failure.storage }
        defer { ap.wipe() }
        return try openHardenedMiddle(middle, header: header, ap: ap)
    }

    /// O mesmo, com o AP ja derivado (a calculadora: um Argon2 so, o do bilhete). Quem chama zera o AP.
    private func openHardenedMiddle(_ middle: SecureBytes, header: HardenedHeader, ap: SecureBytes) throws -> SecureBytes {
        let password = Self.hardenedPassword(ap: ap, salt: header.salt)
        defer { password.wipe() }
        let opened: PINUnwrap
        do {
            opened = try middle.withUnsafeData { body in
                try password.withUnsafeData { try wrapper.unwrapPIN(body, slot: header.pinKey, label: header.label, password: $0) }
            }
        } catch EnclaveError.wrongPassword {
            throw Failure.wrongPIN(remainingBeforeWipe: nil)
        } catch EnclaveError.locked, EnclaveError.notEvaluated {
            // O celular bloqueou antes de a chave do PIN avaliar a senha, ou nenhuma chave podia responder: nada foi conferido.
            throw PINNotChecked()
        } catch EnclaveError.keyMissing {
            // O wrapper diz "sem chave" para qualquer falha da busca: perdido so se o SE
            // confirmar que ela nao existe. Senao, nada foi conferido, e a tentativa volta.
            if hardenedPINKeyState(header) == .absent { throw Failure.hardenedSlotLost }
            throw PINNotChecked()
        } catch {
            throw Failure.storage
        }
        defer { opened.secret.wipe() }
        let rk = try Self.openHardenedInner(opened.secret, ap: ap, header: header)
        // Cabecalho sem rotulo com mais de uma chave na etiqueta (o build 21): a que abriu este miolo e a do registro, e as
        // outras seriam lixo (neste build a coleta so confere, `SecureEnclaveWrapper.deletesByLabel`). O rotulo nao vai para o
        // cabecalho aqui (ele e AAD: mudar e refazer o registro, com o segundo rosto): cada abertura prova as candidatas de
        // novo, e a proxima troca de PIN ou de politica grava na outra geracao, que nasce sem essas sobras.
        if header.label == nil, opened.candidates > 1, let opener = opened.label { wrapper.discardKeys(header.pinKey, keeping: opener) }
        return rk
    }

    /// O que a vigia do `.wait` viu, ja com a RK aberta (PIN e rosto certos).
    ///
    /// - Mesmo cadastro: a vigia abriu o mesmo miolo, ou nao respondeu e o hash e o gravado.
    ///   O hash e regravado, e uma espera vencida termina (um realinhamento que caiu antes de
    ///   apagar a espera).
    /// - Troca: a chave da vigia nao existe mais, ou nao respondeu e o hash e outro (ou falta):
    ///   sem espera, ela comeca, conferida; com a espera correndo, nada muda (so abrir o app
    ///   chega aqui); vencida para o cadastro que a comecou, a vigia realinha; vencida para
    ///   outro, outra espera comeca. Fora de abrir o app, a espera comecada agora recusa.
    ///
    /// Devolve se o cadastro e o conhecido.
    private func settleWatchLocked(_ record: HardenedRecord, opened: HardenedOpening, hold: HardenedHold?, use: HardenedUse) throws -> Bool {
        let now = hardenedDomainState()
        let changed: Bool
        switch opened.watch {
        case .same?:
            changed = false
        case .unknown?:
            let saved = try? store.read(Account.hardenedState, context: nil)
            changed = saved == nil || now == nil || saved != now
        case .gone?, nil:
            changed = true
        }
        if !changed {
            // So a prova do SEP (a vigia abriu o mesmo miolo) regrava o hash. Uma espera vencida
            // termina aqui tambem quando a vigia nao respondeu e o hash e o gravado: antes so a
            // prova a terminava, e a espera que comecou por uma falha passageira da leitura do
            // hash ficava gravada e recomecava cheia a cada reinicio; no Android, cuja vigia por
            // operacao nunca abre sem um segundo pedido, para sempre (revisao dos pendentes de
            // 07/11/2026). Nao abre nada a mais: a troca de cadastro de verdade apaga a chave da
            // vigia (`.gone`) ou muda o hash do cadastro, e nos dois casos nao chega aqui; e quem
            // forja o hash gravado escreve no chaveiro e apaga a espera do mesmo jeito. Uma espera
            // correndo nunca termina aqui.
            if opened.watch == .same { refreshHardenedState() }
            if let hold, hold.remaining <= 0 { try? store.delete(Account.hardenedHold) }
            return true
        }
        if let hold {
            // Sem o hash de agora, nao se sabe para que cadastro a espera vale: correndo, ela
            // fica como esta; vencida, nada abre ate o hash voltar (nem recomeca uma espera de
            // cadastro nenhum).
            guard let now else {
                if hold.remaining > 0 { return false }
                throw Failure.biometryUnavailable
            }
            if hold.remaining > 0 {
                // Outro cadastro no meio da espera (o dono redefiniu o Face ID, ou alguem
                // cadastrou mais um rosto): ela recomeca cheia, para o cadastro de agora, e a
                // faixa diz o prazo certo. So abrir o app chega aqui.
                if hold.state != now { try startHardenedHold(state: now) }
                return false
            }
            if !hold.state.isEmpty, hold.state == now {
                // Uma queda em qualquer passo termina na proxima abertura: a espera vencida
                // continua la, e a vigia continua vendo a troca.
                try? realignWatchLocked(record, middle: opened.middle, state: now)
                return true
            }
        }
        try startHardenedHold(state: now)
        if use == .operation { throw Failure.biometryHold(seconds: PINPolicy.biometryLossHold) }
        return false
    }

    /// A espera venceu para o cadastro que a comecou: a vigia passa a acompanhar o de agora.
    /// Uma `kand.bio` nova, o mesmo miolo embrulhado por ela, o `update` do rk.and conferido
    /// lendo de volta, o hash regravado e a espera apagada, nessa ordem. A `kand.qualquer` e a
    /// camada dela nao sao tocadas: em nenhum passo o registro deixa de abrir.
    private func realignWatchLocked(_ record: HardenedRecord, middle: SecureBytes, state: Data) throws {
        try wrapper.createKey(.hardenedBiometry)
        var updated = record
        updated.layers[.hardenedBiometry] = try wrapper.wrap(middle, slot: .hardenedBiometry)
        let data = updated.encoded
        try? store.update(data, account: Account.rootHardened)
        guard (try? store.read(Account.rootHardened, context: nil)) == data else { throw Failure.storage }
        writeHardenedState(state)
        try? store.delete(Account.hardenedHold)
    }

    /// A espera do `.wait`, lida depois de rebaseada. Nil sem espera; chaveiro mudo recusa.
    private func hardenedHoldLocked() throws -> HardenedHold? {
        switch store.probe(Account.hardenedHold) {
        case .absent: return nil
        case .unknown: throw Failure.storage
        case .present: break
        }
        rebaseHardenedHoldLocked()
        guard let data = try? store.read(Account.hardenedHold, context: nil), let hold = HardenedHold(data) else {
            return HardenedHold(hold: .startingNow(), state: Data())
        }
        return hold
    }

    /// A troca vista agora: a espera comeca cheia, com o hash do cadastro que a comecou, e so
    /// vale se ficou gravada como foi escrita.
    private func startHardenedHold(state: Data?) throws {
        let record = HardenedHold(hold: .startingNow(), state: state ?? Data()).encoded
        if (try? store.update(record, account: Account.hardenedHold)) == nil {
            try? store.add(record, account: Account.hardenedHold, protection: .standard, context: nil)
        }
        guard (try? store.read(Account.hardenedHold, context: nil)) == record else { throw Failure.storage }
    }

    /// Depois de reiniciar, o prazo gravado com o relogio monotonico antigo nao vale mais: a
    /// espera do `.wait` recomeca cheia a partir de agora, para o mesmo cadastro. Ilegivel,
    /// recomeca de cadastro nenhum (vencida, comeca outra).
    func rebaseHardenedHoldLocked() {
        guard store.probe(Account.hardenedHold) == .present else { return }
        let hold = (try? store.read(Account.hardenedHold, context: nil)).flatMap { HardenedHold($0) }
        guard hold == nil || hold?.hold.isFromAnotherBoot == true else { return }
        try? store.update(HardenedHold(hold: .startingNow(), state: hold?.state ?? Data()).encoded, account: Account.hardenedHold)
    }

    /// O hash do cadastro de rostos diferente do gravado. Nunca decide nada sozinho: so a
    /// mensagem do rosto que nao confirmou diz que so as palavras trazem de volta (na trava, se
    /// o cadastro mudou; nas outras, se o Face ID foi redefinido).
    public var hardenedEnrollmentChanged: Bool {
        guard let saved = try? store.read(Account.hardenedState, context: nil), let now = hardenedDomainState() else { return false }
        return saved != now
    }

    /// O hash de agora e o gravado quando a politica passou a valer. Sem um dos dois, nao: na
    /// duvida, conta como troca.
    private var hardenedStateMatches: Bool {
        guard let saved = try? store.read(Account.hardenedState, context: nil), let now = hardenedDomainState() else { return false }
        return saved == now
    }

    /// A `kand.bio` abriu: o cadastro e o de quando a chave nasceu. Um hash diferente era so
    /// deriva do sistema.
    private func refreshHardenedState() {
        guard let now = hardenedDomainState() else { return }
        writeHardenedState(now)
    }

    private func writeHardenedState(_ state: Data) {
        if (try? store.read(Account.hardenedState, context: nil)) == state { return }
        try? store.delete(Account.hardenedState)
        try? store.add(state, account: Account.hardenedState, protection: .standard, context: nil)
    }

    // MARK: Gravar e conferir

    /// Monta o registro com o PIN e a geracao `pinKey` da chave do PIN (criada aqui, no lugar
    /// da que houver nela), e embrulha o mesmo miolo por cada camada de fora de `faceChange`.
    /// As chaves de fora ja existem: quem chama decide quais nascem agora e quais o registro
    /// em vigor ja usa (essas nunca sao recriadas). A `kand.qualquer` embrulha o miolo aqui e
    /// em nenhum outro lugar, e nunca a RK (verificar.sh).
    private func buildHardenedRecord(rk: SecureBytes, pin: SecureBytes, pinKey: WrapSlot, faceChange: HardenedFaceChange) throws -> Data {
        let saltBytes = try SecureBytes.random(count: VaultFormat.saltLength)
        let salt = saltBytes.withUnsafeBytes { Array($0) }
        let kdf = pinParameters
        let ap = try KeyDerivation.deriveMasterKey(password: pin, salt: salt, parameters: kdf)
        defer { ap.wipe() }
        let password = Self.hardenedPassword(ap: ap, salt: salt)
        defer { password.wipe() }
        // Nunca recusa por uma sobra na etiqueta: com sobra, o rotulo da chave nova vai no cabecalho (formato 5), autenticado
        // pelo AAD como o resto dele.
        let label = try password.withUnsafeData { try wrapper.createPINKey(pinKey, password: $0) }
        let header = HardenedHeader(pinLength: UInt8(pin.count), pinKey: pinKey, faceChange: faceChange, salt: salt, kdf: kdf, label: label)
        let inner = try Self.sealHardenedInner(rk, ap: ap, header: header)
        defer { inner.wipe() }
        var middleData = try password.withUnsafeData { try wrapper.wrap(inner, slot: pinKey, label: label, password: $0) }
        let middle = SecureBytes(capacity: middleData.count)
        middleData.withUnsafeMutableBytes { raw in
            middle.append(contentsOf: raw.bindMemory(to: UInt8.self).withMemoryRebound(to: UInt8.self) { UnsafeBufferPointer($0) })
            // O miolo e o "rosto ja passou": nao fica num Data solto.
            if let base = raw.baseAddress { memset_s(base, raw.count, 0, raw.count) }
        }
        defer { middle.wipe() }
        var layers: [WrapSlot: Data] = [:]
        if faceChange.layers.contains(.hardenedBiometry) {
            layers[.hardenedBiometry] = try wrapper.wrap(middle, slot: .hardenedBiometry)
        }
        if faceChange.layers.contains(.hardenedBiometryAny) {
            layers[.hardenedBiometryAny] = try wrapper.wrap(middle, slot: .hardenedBiometryAny)
        }
        return HardenedRecord(header: header, layers: layers).encoded
    }

    /// A prova de que o registro abre com este PIN e este rosto e devolve esta RK; na `.wait`,
    /// tambem que a vigia abre na mesma sessao (ou, sem resposta dela, que o cadastro de agora
    /// e `state`). Nao conta: so roda com a RK ja aberta.
    private func verifyHardened(_ data: Data, pin: SecureBytes, reason: String, matches rk: SecureBytes, state: Data?) throws {
        let record = try HardenedRecord.parse(data)
        let opened = try openHardenedRecord(record, pin: pin, reason: reason)
        defer {
            opened.rk.wipe()
            opened.middle.wipe()
        }
        guard Hash.constantTimeEqual(opened.rk, rk) else { throw Failure.storage }
        switch opened.watch {
        case nil, .same?:
            return
        case .unknown?:
            guard let state, hardenedDomainState() == state else { throw Failure.storage }
        case .gone?:
            throw Failure.storage
        }
    }

    private func discardHardenedLocked() {
        try? store.delete(Account.rootHardened)
        try? store.delete(Account.hardenedState)
        try? store.delete(Account.hardenedHold)
        // O bilhete da calculadora so existe no reforcado: sai junto (a marca do modo fica).
        try? store.delete(Account.calculatorTicket)
        Self.hardenedKeys.forEach(wrapper.deleteKey)
    }

    /// Leva o que sobrou de uma transicao para o estado que o modo diz. So com respostas
    /// definitivas; com os dois slots, nada (o PIN certo resolve).
    ///
    /// No reforcado, so as sobras do modo normal: as chaves do reforcado dependem do
    /// cabecalho, e o cabecalho em claro so vale depois de autenticado
    /// (`sweepHardenedKeysLocked`). Antes, isto lia o cabecalho sem autenticar, e trocar o
    /// byte das camadas entre 1 e 2 fazia a volta ao app apagar a chave de fora em vigor
    /// (revisao das tres politicas, B3).
    func sweepHardenedLocked() {
        switch securityMode {
        case .hardened:
            for account in [Account.rootByBiometry, Account.biometryState, Account.biometryHold, Account.biometryLost, Account.pinKDF, Account.pinLength,
                            Account.pinKDF + Account.pendingSuffix, Account.pinLength + Account.pendingSuffix] {
                try? store.delete(account)
            }
            [WrapSlot.device, .pin, .pinPending, .biometry].forEach(wrapper.deleteKey)
        case .normal:
            guard store.probe(Account.rootHardened) == .absent else { return }
            Self.hardenedKeys.forEach(wrapper.deleteKey)
            try? store.delete(Account.hardenedState)
            try? store.delete(Account.hardenedHold)
        case .unknown:
            return
        }
    }

    /// O que um cabecalho autenticado diz que sobra: a geracao da chave do PIN que ele nao usa,
    /// as chaves de fora que a politica dele nao usa (`.lock`: a `kand.qualquer`; `.continue`:
    /// a `kand.bio`; `.wait`: nenhuma, nem a `kand.bio` morta, que o realinhamento recria), e a
    /// espera fora da `.wait`. So com `header` provado: depois de uma abertura (o AAD da camada
    /// interna o autentica) ou de um commit que o cofre acabou de gravar e conferir. Antes do
    /// commit de uma troca o cabecalho antigo manda, depois o novo: o registro em vigor nunca
    /// aponta para uma chave que isto apaga.
    private func sweepHardenedKeysLocked(_ header: HardenedHeader) {
        let policy = header.faceChange
        wrapper.deleteKey(header.pinKey == .hardenedPINA ? .hardenedPINB : .hardenedPINA)
        // Com rotulo, as outras chaves da etiqueta em vigor sao sobras que o iOS nao deixou apagar: melhor esforco, nunca bloqueia.
        if let label = header.label { wrapper.discardKeys(header.pinKey, keeping: label) }
        for slot in [WrapSlot.hardenedBiometry, .hardenedBiometryAny] where !policy.layers.contains(slot) {
            wrapper.deleteKey(slot)
        }
        if policy != .wait { try? store.delete(Account.hardenedHold) }
    }

    // MARK: Ligar, desligar, trocar o PIN, trocar a politica

    /// Liga. Uma chamada, sincrona, fora do MainActor: PIN e rosto pelo caminho de hoje,
    /// `check` com a RK (a conferencia das palavras), as chaves de fora de `faceChange`
    /// criadas, o rk.and gravado e aberto de novo com PIN e rosto, e so entao o commit
    /// (apagar o rk.pin).
    ///
    /// `check` roda sob a trava do cofre: nunca pode chamar o `RootKeyVault` (a trava nao e
    /// recursiva). Abrir carteiras pelo `WalletVault` pode.
    public func enableHardened(pin: SecureBytes, reason: String, confirmReason: String, faceChange: HardenedFaceChange = .continue,
                               check: (SecureBytes) throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        switch securityMode {
        case .hardened: throw Failure.hardenedModeActive
        case .unknown: throw Failure.storage
        case .normal: break
        }
        // A promocao que nao terminou (o principal ausente, o pendente em vigor) nao barra: o PIN certo logo abaixo abre o
        // pendente e promove, e a conferencia depois dele decide (revisao 3, MEDIO-1).
        let unpromoted = store.probe(Account.rootByPIN) == .absent && store.probe(Account.rootByPIN + Account.pendingSuffix) == .present
        guard unpromoted || slotVersion(suffix: "") == 2 else { throw Failure.hardenedBlocked(.legacySlot) }
        switch store.probe(Account.rootByPIN + Account.pendingSuffix) {
        case .absent: break
        case .present: if !unpromoted { throw Failure.hardenedBlocked(.changePending) }
        case .unknown: throw Failure.storage
        }
        guard store.probe(Account.rootByBiometry) == .present, wrapper.probeKey(.biometry) == .present else {
            throw Failure.hardenedBlocked(.biometryOff)
        }
        let hold = try biometryHoldRemainingChecked()
        guard hold <= 0 else { throw Failure.biometryHold(seconds: hold) }
        guard hardenedBiometryStatus() == .ready else { throw Failure.hardenedBlocked(.biometryUnavailable) }
        let stateBefore = hardenedDomainState()

        // 1. PIN e o rosto do slot de hoje (A1): prova que o cadastro e o de quando o Face
        //    ID foi ligado, e conta tentativa como sempre.
        let rk = try unlockWithPINAndBiometryLocked(pin: pin, reason: reason)
        defer { rk.wipe() }
        // A promocao que o PIN acabou de fazer nao deu certo: como antes, a troca pendente barra.
        if unpromoted, slotVersion(suffix: "") != 2 || store.probe(Account.rootByPIN + Account.pendingSuffix) != .absent {
            throw Failure.hardenedBlocked(.changePending)
        }
        try check(rk)
        // 2. Sobras de uma ativacao interrompida: so agora, com o slot do PIN provado vivo.
        discardHardenedLocked()
        // 3. Chaves novas e o registro.
        let committed: HardenedHeader
        do {
            for slot in faceChange.layers { try wrapper.createKey(slot) }
            let record = try buildHardenedRecord(rk: rk, pin: pin, pinKey: .hardenedPINA, faceChange: faceChange)
            try store.add(record, account: Account.rootHardened, protection: .standard, context: nil)
            if let state = stateBefore { try store.add(state, account: Account.hardenedState, protection: .standard, context: nil) }
            // 4. Conferir lendo do chaveiro e abrindo de verdade: segundo Face ID.
            guard let stored = try store.read(Account.rootHardened, context: nil) else { throw Failure.storage }
            try verifyHardened(stored, pin: pin, reason: confirmReason, matches: rk, state: stateBefore)
            guard hardenedDomainState() == stateBefore else { throw Failure.biometryChanged }
            committed = try HardenedRecord.parse(stored).header
        } catch {
            discardHardenedLocked()
            throw error is Failure ? error : Failure.storage
        }
        // 5. Commit. Daqui em diante nada apaga o rk.and por falha.
        try? store.delete(Account.rootByPIN)
        guard store.probe(Account.rootByPIN) == .absent else { throw Failure.storage }
        // 6. Limpeza; se parar no meio, a varredura e a proxima abertura terminam.
        sweepHardenedLocked()
        sweepHardenedKeysLocked(committed)
        // 7. Com o modo calculadora ligado, o bilhete da chave do PIN nova. Falhou: a calculadora
        //    cai no rosto antes do PIN (o estado de defeito do adendo), e nada do commit desfaz.
        if store.probe(Account.calculatorMode) == .present { try? writeCalculatorTicketLocked(header: committed, pin: pin) }
    }

    /// Desliga: PIN e rosto no rk.and (fora da espera do `.wait`), o slot do PIN gravado e
    /// conferido (a partir dai o modo normal manda), o Face ID religado e conferido (segundo
    /// rosto; se falhar, fica desligado), e o rk.and sai. Devolve se o Face ID voltou.
    ///
    /// O Face ID volta sem a espera do A1 so quando o reforcado reconhece o cadastro: a
    /// `kand.bio` abriu (`.lock`), a vigia disse "o mesmo" (`.wait`), ou o hash e o gravado
    /// (`.continue`). Senao, a marca de perdido e gravada antes do slot do PIN: o
    /// `enableBiometry` comeca a espera ao religar, e sem o Face ID religado o que pede PIN e
    /// rosto recusa ate o dono religar, como numa queda do A1.
    @discardableResult
    public func disableHardened(pin: SecureBytes, reason: String, biometryReason: String) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        let (rk, same) = try openHardenedLocked(pin: pin, reason: reason, use: .operation)
        defer { rk.wipe() }
        if !same {
            if store.probe(Account.biometryLost) != .present {
                try? store.add(Data([1]), account: Account.biometryLost, protection: .standard, context: nil)
            }
            guard store.probe(Account.biometryLost) == .present else { throw Failure.storage }
        }
        do {
            try writePINSlot(rk: rk, pin: pin, kdf: pinParameters, suffix: "")
            try confirm(pin: pin, suffix: "", matches: rk)
        } catch {
            // O rk.pin sai e e conferido antes da chave dele: um rk.pin sem chave tiraria o
            // cofre do reforcado com um slot que nao abre (revisao do modo reforcado).
            if !same { try? store.delete(Account.biometryLost) }
            try? store.delete(Account.rootByPIN)
            guard store.probe(Account.rootByPIN) == .absent else { throw Failure.storage }
            deleteSlot(suffix: "")
            wrapper.deleteKey(.pin)
            throw error is Failure ? error : Failure.storage
        }
        // A conferencia do rosto e a do proprio `enableBiometry`; falhou, fica desligado.
        let restored = (try? enableBiometry(rk: rk, reason: biometryReason)) != nil
        discardHardenedLocked()
        // Modo calculadora sem o Face ID religado: a calculadora prometeria PIN e rosto e abriria so com o PIN. O modo
        // sai junto, com a presenca que este desligar ja pediu (PIN e rosto); a tela diz.
        if !restored, store.probe(Account.calculatorMode) != .absent { try? clearCalculatorLocked() }
        return restored
    }

    /// Troca o PIN no modo reforcado, mantendo a politica e as chaves de fora: a chave do PIN
    /// alterna (a/b), o registro novo e aberto com PIN novo e rosto antes, e o commit e a
    /// troca no lugar do rk.and (atomica). Na espera do `.wait`, recusa.
    public func changeHardenedPIN(currentPIN: SecureBytes, newPIN: SecureBytes, reason: String, confirmReason: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard Self.isWellFormed(newPIN) else { throw Failure.malformedPIN }
        let rk = try openHardenedLocked(pin: currentPIN, reason: reason, use: .operation).rk
        defer { rk.wipe() }
        try replaceHardenedLocked(rk: rk, pin: newPIN, target: nil, confirmReason: confirmReason)
    }

    /// Muda o que acontece quando o Face ID muda. PIN e rosto (uma tentativa contada; na
    /// espera do `.wait`, recusa antes), `check` com a RK so na ida para `.lock` (com a
    /// trava, o papel e o unico caminho de volta: as palavras de cada carteira), o registro
    /// novo montado com a outra geracao da chave do PIN e aberto com o segundo rosto, e o
    /// commit pelo `update` do rk.and. Sair da `.lock` abre pela `kand.bio`: o rosto de agora
    /// prova o mesmo cadastro. A mesma politica nao pede nada.
    ///
    /// `check` roda sob a trava do cofre: nunca pode chamar o `RootKeyVault`.
    public func setHardenedFaceChange(_ target: HardenedFaceChange, pin: SecureBytes, reason: String, confirmReason: String,
                                      check: (SecureBytes) throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        switch securityMode {
        case .unknown: throw Failure.storage
        case .normal: throw Failure.notHardened
        case .hardened: break
        }
        guard try readHardened().header.faceChange != target else { return }
        let rk = try openHardenedLocked(pin: pin, reason: reason, use: .operation).rk
        defer { rk.wipe() }
        if target == .lock { try check(rk) }
        try replaceHardenedLocked(rk: rk, pin: pin, target: target, confirmReason: confirmReason)
    }

    /// Troca o rk.and no lugar, com a outra geracao da chave do PIN: a maquina da troca de PIN
    /// (`target` nil, a mesma politica) e da troca de politica.
    ///
    /// As chaves de fora que o registro em vigor ja usa sao reaproveitadas, nunca recriadas;
    /// as que faltam para a politica nova nascem agora. O registro novo e aberto com o PIN e o
    /// rosto (o segundo Face ID, que nao conta tentativa: recusado, volta como cancelado) antes
    /// do commit, que e o `update` do rk.and, e o que ficou gravado decide, nao o retorno do
    /// update. Antes do commit o cabecalho antigo manda, e a varredura so apaga o que nasceu
    /// aqui; depois, o novo, e a varredura apaga a geracao antiga e as chaves de fora que a
    /// politica nova nao usa.
    private func replaceHardenedLocked(rk: SecureBytes, pin: SecureBytes, target: HardenedFaceChange?, confirmReason: String) throws {
        guard let old = try? store.read(Account.rootHardened, context: nil) else { throw Failure.storage }
        let current = try HardenedRecord.parse(old)
        let from = current.header.faceChange
        let to = target ?? from
        let nextKey: WrapSlot = current.header.pinKey == .hardenedPINA ? .hardenedPINB : .hardenedPINA
        let born = to.layers.filter { !from.layers.contains($0) }
        let fresh = [nextKey] + born
        let stateBefore = hardenedDomainState()
        // A vigia que nasce agora acompanha o cadastro de agora; a reaproveitada, o gravado.
        let state: Data? = born.contains(.hardenedBiometry) ? stateBefore : (try? store.read(Account.hardenedState, context: nil)) ?? nil
        wrapper.deleteKey(nextKey)
        let record: Data
        do {
            for slot in born { try wrapper.createKey(slot) }
            record = try buildHardenedRecord(rk: rk, pin: pin, pinKey: nextKey, faceChange: to)
            try verifyHardened(record, pin: pin, reason: confirmReason, matches: rk, state: state)
            if born.contains(.hardenedBiometry) {
                guard hardenedDomainState() == stateBefore else { throw Failure.biometryChanged }
            }
        } catch Failure.biometryNotConfirmed {
            fresh.forEach(wrapper.deleteKey)
            throw Failure.cancelled
        } catch {
            fresh.forEach(wrapper.deleteKey)
            throw error is Failure ? error : Failure.storage
        }
        try? store.update(record, account: Account.rootHardened)
        guard let stored = try? store.read(Account.rootHardened, context: nil) else { throw Failure.storage }
        if stored == record {
            // Uma chave nova sumiu depois do commit: volta o registro antigo, conferido, antes
            // de recusar. Sem isso, o rk.and gravado apontaria para uma chave que nao existe e
            // a varredura apagaria as antigas (segunda revisao do modo reforcado, N2).
            // A chave do PIN nova pelo rotulo do cabecalho gravado: sem ele, uma sobra na etiqueta respondia "presente" mesmo
            // com a nova sumida (rodada 2, revisao 1, B1).
            let committedLabel = (try? HardenedRecord.parse(record))?.header.label
            guard fresh.allSatisfy({ wrapper.probeKey($0, label: $0 == nextKey ? committedLabel : nil) == .present }) else {
                try? store.update(old, account: Account.rootHardened)
                guard (try? store.read(Account.rootHardened, context: nil)) == old else { throw Failure.storage }
                fresh.forEach(wrapper.deleteKey)
                throw Failure.storage
            }
            if born.contains(.hardenedBiometry), let stateBefore { writeHardenedState(stateBefore) }
            sweepHardenedLocked()
            if let header = try? HardenedRecord.parse(record).header {
                sweepHardenedKeysLocked(header)
                // A chave do PIN alternou e o sal e outro: o bilhete da calculadora e refeito para o
                // registro novo. Sem ele, o velho aponta para o cabecalho antigo e a calculadora cai
                // no rosto antes do PIN, nunca num PIN certo lido como errado.
                if store.probe(Account.calculatorMode) == .present {
                    if (try? writeCalculatorTicketLocked(header: header, pin: pin)) == nil { try? store.delete(Account.calculatorTicket) }
                }
            }
        } else if stored == old {
            fresh.forEach(wrapper.deleteKey)
            throw Failure.storage
        } else {
            throw Failure.storage
        }
    }
}

// MARK: - Modo calculadora

/// O bilhete de teste do modo calculadora com o Super Security (`and.calc`, adendo, opcao (c)):
/// 32 bytes sorteados, embrulhados pela mesma `kand.pin` do rk.and com a mesma senha de
/// aplicativo derivada do PIN. Abrir o bilhete responde so "o PIN e este" ou "nao e": a RK
/// continua exigindo as duas camadas do rk.and.
///
/// Formato 1: versao (1) | chave do PIN (1: 0 = a, 1 = b) | digesto do cabecalho do rk.and (32)
/// | SHA-256 do token (32) | ECIES da `kand.pin`. O digesto amarra o bilhete ao cabecalho em vigor
/// (sal, custo e geracao da chave): um bilhete de outra geracao nunca e aberto, e a calculadora
/// cai no rosto antes do PIN em vez de ler um PIN certo como errado.
struct CalculatorTicket: Equatable {
    static let version: UInt8 = 1
    static let headerInfo = Array("escalibur-wallet/v1/and.calc".utf8)

    var pinKey: WrapSlot
    var headerDigest: [UInt8]
    var tokenHash: [UInt8]
    var blob: Data

    static func digest(_ header: HardenedHeader) -> [UInt8] { Hash.sha256(headerInfo + header.encoded) }

    var encoded: Data {
        Data([Self.version, pinKey == .hardenedPINA ? 0 : 1] + headerDigest + tokenHash) + blob
    }

    init(pinKey: WrapSlot, headerDigest: [UInt8], tokenHash: [UInt8], blob: Data) {
        self.pinKey = pinKey
        self.headerDigest = headerDigest
        self.tokenHash = tokenHash
        self.blob = blob
    }

    init?(_ data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count > 66, bytes[0] == Self.version, bytes[1] <= 1 else { return nil }
        pinKey = bytes[1] == 0 ? .hardenedPINA : .hardenedPINB
        headerDigest = Array(bytes[2..<34])
        tokenHash = Array(bytes[34..<66])
        blob = Data(bytes[66...])
    }

    /// O bilhete e do cabecalho em vigor.
    func matches(_ header: HardenedHeader) -> Bool {
        pinKey == header.pinKey && Hash.constantTimeEqual(headerDigest, Self.digest(header))
    }
}

extension RootKeyVault {
    /// O "=" da calculadora que nao abriu a carteira.
    ///
    /// `pinConfirmed` so e verdadeiro quando o PIN foi conferido e estava certo (o contador ja
    /// zerou): so entao a tela pode explicar o que falta (a espera do Face ID que mudou, o
    /// bloqueio do sistema). Em todo o resto a calculadora so mostra o numero, sem sinal nenhum.
    public struct CalculatorRefusal: Error, Equatable, Sendable {
        public let failure: Failure
        public let pinConfirmed: Bool
        /// So no Face ID desligado (`biometryNotEnabled` com o PIN certo): a tela explica, e o dono confirma com
        /// `acknowledgeCalculatorNotice` antes de o PIN abrir sozinho, no proximo "=".
        public let notice: CalculatorNoticePass?

        public init(failure: Failure, pinConfirmed: Bool, notice: CalculatorNoticePass? = nil) {
            self.failure = failure
            self.pinConfirmed = pinConfirmed
            self.notice = notice
        }
    }

    /// A tela "Face ID desligado" mostrada depois do PIN certo. So este identificador sai do cofre; vale 2 minutos,
    /// uma vez, e sai ao travar e ao ir para o fundo (`discardHardenedFace`).
    public struct CalculatorNoticePass: Sendable, Equatable {
        let id: UUID
    }

    /// O recibo de um ligar do modo calculadora: so ele desfaz a marca recem-gravada (`revertCalculatorMark`), uma
    /// vez e por 2 minutos. Nao abre nada.
    public struct CalculatorEnableReceipt: Sendable, Equatable {
        let id: UUID
    }

    static let calculatorPassLifetime: TimeInterval = 120

    /// O modo calculadora esta marcado no cofre? Item comum, lido sem a RK: a raiz decide com o
    /// app travado. "Nao sei" fica "nao sei". So le.
    public var calculatorModeState: ItemState { store.probe(Account.calculatorMode) }

    /// O bilhete do Super Security existe e e do cabecalho em vigor. Para a tela de Ajustes e os
    /// testes; a calculadora confere de novo. So le.
    public var calculatorTicketReady: Bool {
        guard securityMode == .hardened, let record = try? readHardened(), let ticket = readCalculatorTicket() else { return false }
        return ticket.matches(record.header)
    }

    // MARK: O "="

    /// O PIN digitado na calculadora e depois o rosto (projeto, parte B; adendo, opcoes (c) e (ii)).
    /// Bloqueia a thread durante o Argon2 e o Face ID: chamar fora do MainActor.
    ///
    /// - Modo normal: o PIN pelo `unlockLocked`, que conta e zera no acerto, mas nunca apaga. Com o
    ///   PIN certo, o Face ID do slot de hoje e a RK das duas comparadas em tempo constante. O Face ID
    ///   que caiu (cadastro de rostos trocado, rosto apagado) comeca a espera de 24 horas, e so
    ///   depois dela o PIN abre sozinho: abrir na hora deixaria quem sabe o codigo do iPhone
    ///   cadastrar o proprio rosto e passar.
    /// - Super Security: o bilhete `and.calc` confere o PIN (conta antes, nunca apaga), e so com
    ///   "sim" vem o rosto, que abre a camada de fora; o miolo abre com o mesmo AP, um Argon2 so.
    ///   Sem o bilhete, ou com um de outra geracao, o fluxo de hoje: o rosto antes do PIN, que
    ///   entrega o disfarce, mas so nesse estado de defeito.
    ///
    /// Nenhuma recusa daqui apaga nada. Sempre `CalculatorRefusal`.
    public func unlockFromCalculator(pin: SecureBytes, reason: String) throws -> SecureBytes {
        lock.lock(); defer { lock.unlock() }
        switch securityMode {
        case .unknown: throw CalculatorRefusal(failure: .storage, pinConfirmed: false)
        case .normal: return try calculatorNormalLocked(pin: pin, reason: reason)
        case .hardened: return try calculatorHardenedLocked(pin: pin, reason: reason)
        }
    }

    private static func refusal(_ error: Error, pinConfirmed: Bool) -> CalculatorRefusal {
        if let refusal = error as? CalculatorRefusal { return refusal }
        return CalculatorRefusal(failure: (error as? Failure) ?? .storage, pinConfirmed: pinConfirmed)
    }

    private func calculatorNormalLocked(pin: SecureBytes, reason: String) throws -> SecureBytes {
        let rk: SecureBytes
        do { rk = try unlockLocked(pin: pin, wipes: false) } catch { throw Self.refusal(error, pinConfirmed: false) }
        // Daqui em diante o PIN esta certo e o contador ja zerou.
        do {
            switch store.probe(Account.rootByBiometry) {
            case .unknown:
                throw Failure.storage
            case .absent:
                // Sem o slot do rosto. Correndo a espera do Face ID que caiu, nada abre.
                let hold = try biometryHoldRemainingChecked()
                guard hold <= 0 else { throw Failure.biometryHold(seconds: hold) }
                switch store.probe(Account.biometryLost) {
                case .unknown:
                    throw Failure.storage
                case .present:
                    // O Face ID caiu sem o dono pedir e a espera de 24 horas venceu: o PIN abre (projeto, parte B).
                    return rk
                case .absent:
                    // O Face ID desligado sem queda (estado de defeito: ligar o modo exige o Face ID, desligar o Face
                    // ID com o modo ligado e recusado, e desligar o Super Security sem religar desliga o modo). O
                    // modo promete PIN e rosto: o PIN abre sozinho so depois de o dono passar pela tela que explica.
                    if takeAcknowledgedCalculatorNotice() { return rk }
                    throw CalculatorRefusal(failure: .biometryNotEnabled, pinConfirmed: true, notice: issueCalculatorNotice())
                }
            case .present:
                break
            }
            switch wrapper.probeKey(.biometry) {
            case .absent:
                try biometryLost()
                throw Failure.biometryHold(seconds: (try? biometryHoldRemainingChecked()) ?? PINPolicy.biometryLossHold)
            case .unknown:
                throw Failure.storage
            case .present:
                break
            }
            if hardenedBiometryStatus() == .lockedOut { throw Failure.biometryLockedOut }
            if biometryAvailability() == .gone { throw Failure.biometryUnavailable }
            let check: SecureBytes
            do {
                check = try unlockWithBiometryLocked(reason: reason)
            } catch Failure.biometryChanged {
                throw Failure.biometryHold(seconds: (try? biometryHoldRemainingChecked()) ?? PINPolicy.biometryLossHold)
            }
            defer { check.wipe() }
            guard Hash.constantTimeEqual(check, rk) else { throw Failure.storage }
            return rk
        } catch {
            rk.wipe()
            throw Self.refusal(error, pinConfirmed: true)
        }
    }

    private func calculatorHardenedLocked(pin: SecureBytes, reason: String) throws -> SecureBytes {
        discardFace()
        let record: HardenedRecord
        do { record = try readHardened() } catch { throw Self.refusal(error, pinConfirmed: false) }
        let header = record.header
        // Tamanho nao e segredo; PIN fora de forma nunca gasta tentativa nem pede o rosto.
        guard Self.isWellFormed(pin), pin.count == Int(header.pinLength) else {
            throw CalculatorRefusal(failure: .malformedPIN, pinConfirmed: false)
        }
        guard let ticket = readCalculatorTicket(), ticket.matches(header) else {
            return try calculatorFallbackLocked(pin: pin, reason: reason)
        }

        // A tentativa conta antes de o bilhete ser aberto, como o PIN do modo normal.
        let attempts: AttemptRecord
        do { attempts = try rebasedAttemptsLocked() } catch { throw Self.refusal(error, pinConfirmed: false) }
        let waiting = attempts.remaining()
        guard waiting <= 0 else { throw CalculatorRefusal(failure: .throttled(seconds: waiting), pinConfirmed: false) }
        let next = AttemptRecord.after(failures: attempts.failures + 1)
        do { try store.update(next.encoded, account: Account.attempts) } catch { throw CalculatorRefusal(failure: .storage, pinConfirmed: false) }

        let ap: SecureBytes
        do {
            ap = try KeyDerivation.deriveMasterKey(password: pin, salt: header.salt, parameters: header.kdf)
        } catch {
            refundAttemptLocked(to: attempts, counted: next)
            throw CalculatorRefusal(failure: .storage, pinConfirmed: false)
        }
        defer { ap.wipe() }
        let password = Self.hardenedPassword(ap: ap, salt: header.salt)
        let token: SecureBytes
        do {
            token = try password.withUnsafeData { try wrapper.unwrapPIN(ticket.blob, slot: header.pinKey, label: header.label, password: $0).secret }
            password.wipe()
        } catch EnclaveError.wrongPassword {
            password.wipe()
            // PIN errado: contou, e nunca apaga (politica (ii)).
            throw CalculatorRefusal(failure: .wrongPIN(remainingBeforeWipe: nil), pinConfirmed: false)
        } catch EnclaveError.locked {
            password.wipe()
            // O hardware nem avaliou a senha: nada foi chutado.
            refundAttemptLocked(to: attempts, counted: next)
            throw CalculatorRefusal(failure: .storage, pinConfirmed: false)
        } catch {
            password.wipe()
            // O bilhete nao abre por um motivo que nao e a senha (embrulho estragado, chave que
            // falhou): nada foi conferido. O contador volta, e vale o fluxo de hoje.
            refundAttemptLocked(to: attempts, counted: next)
            return try calculatorFallbackLocked(pin: pin, reason: reason)
        }
        let same = Hash.constantTimeEqual(token.withUnsafeBytes { Hash.sha256($0) }, ticket.tokenHash)
        token.wipe()
        guard same else {
            // A senha passou e o conteudo nao e o gravado: bilhete estragado. Sem conclusao sobre o
            // PIN por ele; o fluxo de hoje decide, contando a tentativa dele.
            refundAttemptLocked(to: attempts, counted: next)
            return try calculatorFallbackLocked(pin: pin, reason: reason)
        }

        // PIN certo: o contador zera, como o PIN certo do modo normal.
        try? store.update(AttemptRecord.zero.encoded, account: Account.attempts)
        try? store.delete(Account.forgotPIN)
        recordPINThisBoot()
        do {
            let epoch = currentFaceEpoch()
            let (current, hold) = try hardenedPrepareLocked(use: .openApp)
            guard current.header == header else { throw Failure.storage }
            let (middle, watch) = try openHardenedFaceLocked(current, reason: reason)
            // O app travou ou foi para o fundo com o Face ID na tela: o rosto nao vale, e o AP sai
            // junto, na volta desta chamada.
            guard currentFaceEpoch() == epoch else {
                middle.wipe()
                throw Failure.cancelled
            }
            let rk: SecureBytes
            do { rk = try openHardenedMiddle(middle, header: header, ap: ap) } catch {
                middle.wipe()
                throw error
            }
            defer { middle.wipe() }
            sweepHardenedKeysLocked(header)
            switch header.faceChange {
            case .lock:
                refreshHardenedState()
            case .continue:
                break
            case .wait:
                do {
                    _ = try settleWatchLocked(current, opened: HardenedOpening(rk: rk, middle: middle, watch: watch), hold: hold, use: .openApp)
                } catch {
                    rk.wipe()
                    throw error
                }
            }
            return rk
        } catch Failure.biometryNotConfirmed {
            // Rosto cancelado ou nao reconhecido: volta para a calculadora em silencio. O PIN certo
            // ja zerou o contador; tentar de novo pede o PIN de novo.
            throw CalculatorRefusal(failure: .cancelled, pinConfirmed: true)
        } catch Failure.wrongPIN {
            // O bilhete aceitou e a chave do PIN recusou: os dois nao concordam, nao e o PIN.
            throw CalculatorRefusal(failure: .storage, pinConfirmed: true)
        } catch is PINNotChecked {
            throw CalculatorRefusal(failure: .storage, pinConfirmed: true)
        } catch {
            throw Self.refusal(error, pinConfirmed: true)
        }
    }

    /// Super Security sem o bilhete em vigor: o fluxo de hoje, com o rosto antes do PIN e uma
    /// tentativa contada como sempre, mas sem apagar.
    private func calculatorFallbackLocked(pin: SecureBytes, reason: String) throws -> SecureBytes {
        do {
            return try openHardenedLocked(pin: pin, reason: reason, use: .openApp, wipes: false).rk
        } catch {
            throw Self.refusal(error, pinConfirmed: false)
        }
    }

    // MARK: Ligar e desligar

    /// Liga o modo calculadora com o PIN e o rosto (decisao do dono 7; projeto, "Ligar o modo").
    /// Modo normal: o Face ID tem de estar ligado e vivo, e a presenca e a do A1 (PIN e rosto). Super
    /// Security: PIN e rosto pelo rk.and, e o bilhete `and.calc` gravado e aberto de novo antes da
    /// marca. A marca vem por ultimo: sem ela, nada mudou.
    @discardableResult
    public func enableCalculatorMode(pin: SecureBytes, reason: String) throws -> CalculatorEnableReceipt {
        lock.lock(); defer { lock.unlock() }
        switch securityMode {
        case .unknown:
            throw Failure.storage
        case .normal:
            try requireBiometryForCalculatorLocked()
            let rk = try unlockWithPINAndBiometryLocked(pin: pin, reason: reason)
            rk.wipe()
            // O rosto passou de verdade: o slot continua la depois do PIN e do Face ID.
            guard store.probe(Account.rootByBiometry) == .present else { throw Failure.biometryNotEnabled }
            try markCalculatorLocked()
        case .hardened:
            let rk = try openHardenedLocked(pin: pin, reason: reason, use: .operation).rk
            rk.wipe()
            try enableCalculatorHardenedLocked(pin: pin)
        }
        return issueCalculatorReceiptLocked()
    }

    /// O mesmo no Super Security com o rosto ja confirmado antes do PIN (`hardenedFace`).
    @discardableResult
    public func enableCalculatorMode(pin: SecureBytes, face: HardenedFacePass) throws -> CalculatorEnableReceipt {
        lock.lock(); defer { lock.unlock() }
        guard securityMode == .hardened else { throw Failure.notHardened }
        let rk = try unlockHardenedFaceLocked(pin: pin, face: face, use: .operation)
        rk.wipe()
        try enableCalculatorHardenedLocked(pin: pin)
        return issueCalculatorReceiptLocked()
    }

    /// Desliga com a mesma presenca de ligar (adendo, 3). O PIN certo zerou o contador antes, o que
    /// fecha o furo do apagar acumulado. Depois, a marca e o bilhete saem, conferidos.
    public func disableCalculatorMode(pin: SecureBytes, reason: String) throws {
        lock.lock(); defer { lock.unlock() }
        switch securityMode {
        case .unknown:
            throw Failure.storage
        case .normal:
            let rk = try unlockWithPINAndBiometryLocked(pin: pin, reason: reason)
            rk.wipe()
        case .hardened:
            let rk = try openHardenedLocked(pin: pin, reason: reason, use: .operation).rk
            rk.wipe()
        }
        try clearCalculatorLocked()
    }

    public func disableCalculatorMode(pin: SecureBytes, face: HardenedFacePass) throws {
        lock.lock(); defer { lock.unlock() }
        guard securityMode == .hardened else { throw Failure.notHardened }
        let rk = try unlockHardenedFaceLocked(pin: pin, face: face, use: .operation)
        rk.wipe()
        try clearCalculatorLocked()
    }

    /// Desfaz a marca do ligar que deu `receipt`, quando a troca do icone falhou logo depois: o modo nao fica meio
    /// ligado. So com o recibo desse ligar, uma vez e dentro de 2 minutos; sem recibo valido, nada muda. Assim nenhum
    /// caminho tira a marca (e devolve o apagar depois de erros, com erros da calculadora acumulados) sem o PIN e o
    /// rosto de agora (revisao final, P1). Devolve se desfez.
    @discardableResult
    public func revertCalculatorMark(receipt: CalculatorEnableReceipt) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let current = calculatorReceipt, current.id == receipt.id else { return false }
        calculatorReceipt = nil
        guard PINPolicy.uptime <= current.expires else { return false }
        return (try? clearCalculatorLocked()) != nil
    }

    private func issueCalculatorReceiptLocked() -> CalculatorEnableReceipt {
        let id = UUID()
        calculatorReceipt = (id, PINPolicy.uptime + Self.calculatorPassLifetime)
        return CalculatorEnableReceipt(id: id)
    }

    /// O dono viu a tela do Face ID desligado: o proximo "=" com o PIN certo abre, uma vez, dentro de 2 minutos.
    public func acknowledgeCalculatorNotice(_ pass: CalculatorNoticePass) {
        faceLock.lock(); defer { faceLock.unlock() }
        guard let current = calculatorNotice, current.id == pass.id, PINPolicy.uptime <= current.expires else {
            calculatorNotice = nil
            return
        }
        calculatorNotice = (current.id, PINPolicy.uptime + Self.calculatorPassLifetime, true)
    }

    private func issueCalculatorNotice() -> CalculatorNoticePass {
        faceLock.lock(); defer { faceLock.unlock() }
        let id = UUID()
        calculatorNotice = (id, PINPolicy.uptime + Self.calculatorPassLifetime, false)
        return CalculatorNoticePass(id: id)
    }

    /// A tela foi vista e confirmada, e ainda vale: consome.
    private func takeAcknowledgedCalculatorNotice() -> Bool {
        faceLock.lock(); defer { faceLock.unlock() }
        guard let current = calculatorNotice, current.acknowledged, PINPolicy.uptime <= current.expires else { return false }
        calculatorNotice = nil
        return true
    }

    /// Ligar no modo normal pede o Face ID ligado e vivo: o slot, a chave do SE, nenhuma queda
    /// pendente e o Face ID disponivel para o app agora.
    private func requireBiometryForCalculatorLocked() throws {
        let slot = store.probe(Account.rootByBiometry)
        let lost = store.probe(Account.biometryLost)
        guard slot != .unknown, lost != .unknown else { throw Failure.storage }
        guard slot == .present, lost == .absent else { throw Failure.biometryNotEnabled }
        switch wrapper.probeKey(.biometry) {
        case .present: break
        case .absent: throw Failure.biometryNotEnabled
        case .unknown: throw Failure.storage
        }
        guard biometryAvailability() == .available else { throw Failure.biometryUnavailable }
    }

    private func enableCalculatorHardenedLocked(pin: SecureBytes) throws {
        let header = try readHardened().header
        try writeCalculatorTicketLocked(header: header, pin: pin)
        do {
            try markCalculatorLocked()
        } catch {
            try? store.delete(Account.calculatorTicket)
            throw error
        }
    }

    private func markCalculatorLocked() throws {
        if store.probe(Account.calculatorMode) != .present {
            do { try store.add(Data([1]), account: Account.calculatorMode, protection: .standard, context: nil) } catch { throw Failure.storage }
        }
        guard store.probe(Account.calculatorMode) == .present else { throw Failure.storage }
    }

    private func clearCalculatorLocked() throws {
        calculatorReceipt = nil
        try? store.delete(Account.calculatorMode)
        try? store.delete(Account.calculatorTicket)
        guard store.probe(Account.calculatorMode) == .absent else { throw Failure.storage }
    }

    // MARK: O bilhete

    func readCalculatorTicket() -> CalculatorTicket? {
        guard let data = try? store.read(Account.calculatorTicket, context: nil) else { return nil }
        return CalculatorTicket(data)
    }

    /// Grava o bilhete para `header`, com o PIN que acabou de abrir (ou de gravar) o rk.and, e
    /// confere lendo de volta e abrindo com a mesma senha. Falhou, o bilhete sai.
    func writeCalculatorTicketLocked(header: HardenedHeader, pin: SecureBytes) throws {
        try? store.delete(Account.calculatorTicket)
        let ap = try KeyDerivation.deriveMasterKey(password: pin, salt: header.salt, parameters: header.kdf)
        defer { ap.wipe() }
        let password = Self.hardenedPassword(ap: ap, salt: header.salt)
        defer { password.wipe() }
        let token = try SecureBytes.random(count: 32)
        defer { token.wipe() }
        let hash = token.withUnsafeBytes { Hash.sha256($0) }
        do {
            let blob = try password.withUnsafeData { try wrapper.wrap(token, slot: header.pinKey, label: header.label, password: $0) }
            let ticket = CalculatorTicket(pinKey: header.pinKey, headerDigest: CalculatorTicket.digest(header), tokenHash: hash, blob: blob)
            try store.add(ticket.encoded, account: Account.calculatorTicket, protection: .standard, context: nil)
            guard let stored = try store.read(Account.calculatorTicket, context: nil), stored == ticket.encoded else { throw Failure.storage }
            let check = try password.withUnsafeData { try wrapper.unwrapPIN(blob, slot: header.pinKey, label: header.label, password: $0).secret }
            defer { check.wipe() }
            guard Hash.constantTimeEqual(check, token) else { throw Failure.storage }
        } catch {
            try? store.delete(Account.calculatorTicket)
            throw error is Failure ? error : Failure.storage
        }
    }

    /// O bilhete so vale no reforcado e com o modo ligado: fora disso, sai (desligar interrompido,
    /// a volta ao modo normal). So com respostas definitivas.
    func sweepCalculatorTicketLocked() {
        guard store.probe(Account.calculatorTicket) == .present else { return }
        let mode = securityMode
        let mark = store.probe(Account.calculatorMode)
        if mode == .normal || mark == .absent { try? store.delete(Account.calculatorTicket) }
    }
}
