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

#if canImport(LocalAuthentication)
/// Uma pergunta sincrona ao servico de autenticacao do sistema, com prazo.
///
/// A pergunta roda numa thread da fila global e quem perguntou espera ate `seconds`. Sem resposta, quem perguntou segue com o
/// `unknown` que deu (o "nao se sabe" que o caminho dele ja trata), e a thread presa fica so com a pergunta: nenhuma trava.
/// Enquanto uma pergunta vencida nao volta, as seguintes nem saem: `unknown` na hora, sem outra espera e sem empilhar
/// threads num servico mudo. Quando ela volta, tudo como antes.
///
/// Nunca decide nada: so troca "espera para sempre" por "nao se sabe". O que abre o cofre continua sendo o SEP.
public final class SystemAuthDeadline: @unchecked Sendable {
    /// O prazo de producao.
    public static let standard: TimeInterval = 2
    /// A do processo: o cofre e as telas dividem a mesma marca de servico mudo.
    public static let shared = SystemAuthDeadline(seconds: standard)

    private final class Flight<Value>: @unchecked Sendable {
        var answer: Value?
        var abandoned = false
        let done = DispatchSemaphore(value: 0)
    }

    private let seconds: TimeInterval
    private let gate = NSLock()
    /// As perguntas que passaram do prazo e ainda nao voltaram. Sob `gate`.
    private var overdue = 0

    public init(seconds: TimeInterval) {
        self.seconds = seconds
    }

    /// Ha pergunta vencida que ainda nao voltou.
    public var isWaitingOnService: Bool {
        gate.lock(); defer { gate.unlock() }
        return overdue > 0
    }

    public func read<Value: Sendable>(unknown: Value, _ ask: @escaping @Sendable () -> Value) -> Value {
        readAnswered(unknown: unknown, ask).value
    }

    /// O mesmo, dizendo no mesmo ato (sob o `gate`) se o servico respondeu. Quem precisa separar "nao respondeu" de
    /// "respondeu que nao ha" usa esta: perguntar depois, a parte, deixava passar a resposta que chegasse entre as duas.
    public func readAnswered<Value: Sendable>(unknown: Value, _ ask: @escaping @Sendable () -> Value) -> (value: Value, answered: Bool) {
        if isWaitingOnService { return (unknown, false) }
        let flight = Flight<Value>()
        DispatchQueue.global(qos: .userInitiated).async {
            let answer = ask()
            self.gate.lock()
            flight.answer = answer
            if flight.abandoned { self.overdue -= 1 }
            self.gate.unlock()
            flight.done.signal()
        }
        _ = flight.done.wait(timeout: .now() + seconds)
        gate.lock(); defer { gate.unlock() }
        if let answer = flight.answer { return (answer, true) }
        flight.abandoned = true
        overdue += 1
        return (unknown, false)
    }
}
#endif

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
        /// O codigo com letras pedido com o modo calculadora ligado: a calculadora so digita numeros. Desligue o modo antes;
        /// nada e desligado sozinho.
        case passcodeNeedsCalculatorOff
        /// Ligar o modo calculadora com um codigo de letras: indisponivel ate voltar a um PIN numerico.
        case calculatorNeedsDigitPIN
        /// Ligar o Face ID nao conseguiu criar ou usar a chave do rosto (o Secure Enclave ou a camada pos-quantica falhou), sem
        /// rosto recusado. Nada mudou; tentar de novo. Antes isto aparecia como "cancelado".
        case biometryKeyFailed
        /// A migracao do slot do PIN para o formato pos-quantico parou numa falha definitiva neste aparelho (o slot novo nao
        /// reabriu depois de reiniciar), e o cofre abre por um slot que ja provou. Trocar o PIN e ligar o Super Security
        /// criariam outro slot novo, nesta mesma versao, apagando o que abre: recusados ate uma versao nova do sistema ou do
        /// app. Nada mudou (terceira revisao de 08/12/2026).
        case postQuantumHeld
        /// O Super Security acabou de passar para o formato pos-quantico e o registro de antes ainda esta guardado, ate o novo
        /// abrir depois de reiniciar. Trocar o PIN, trocar a politica e desligar o modo esperam esse reinicio (cada um deles
        /// regrava o registro, e o de antes sairia sem o novo ter provado). Nada mudou: reiniciar o iPhone, abrir o app e
        /// tentar de novo (quarta revisao de 08/12/2026).
        ///
        /// `openSoonAfterRestart`: o iPhone ja foi reiniciado desde a migracao e o app foi aberto tarde demais para o reinicio
        /// contar (o tempo desde o boot ja passava do ultimo carimbo): a tela diz para reiniciar e abrir o app LOGO em seguida.
        case hardenedSettling(openSoonAfterRestart: Bool)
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
        /// Cofre pos-quantico (06/12/2026): algum registro em vigor ja e hibrido (1 byte). Monotonico: com ele, nenhum embrulho
        /// dos slots de `HybridWrap.slots` volta ao formato de antes. So o apagar (o `deleteAll`) o tira.
        static let postQuantumRequired = "pq.exigido"
        /// As falhas de cada migracao para o formato pos-quantico que nao foram o rosto recusado, com a versao do sistema em
        /// que aconteceram: `pq.falhas.pin`, `pq.falhas.bio`, `pq.falhas.and`. Contagem (1) | versao do sistema (UTF-8).
        static let postQuantumFailures = "pq.falhas."
        /// O canario entre boots (pentest final, 07/12/2026): um embrulho de teste da camada pos-quantica, com o boot e a versao
        /// do sistema em que nasceu (`PostQuantumCanary`). O dos slots do PIN e do miolo do Super Security, e o do rosto.
        static let postQuantumCanary = "pq.canario"
        static let postQuantumCanaryBiometry = "pq.canario.bio"
        /// A marca de que o canario abriu em outro boot, com a versao do sistema em que provou, e se algum registro desse tipo
        /// ja foi gravado no formato novo (`PostQuantumProof`). Sem ela, nada vai para o formato novo pela primeira vez.
        static let postQuantumProven = "pq.provado"
        static let postQuantumProvenBiometry = "pq.provado.bio"
        /// A guarda do slot de antes (revisao de 08/12/2026; docs/cofre-pos-quantico.md §5.8): enquanto ela existe, ha dois
        /// slots do PIN com o MESMO PIN e a mesma RK, o novo (ainda sem prova) e o de antes (que abre), e ela diz qual e o novo
        /// e em que boot ele ja existia (`PINHold`). O de antes so sai depois de o novo abrir num boot posterior, com certeza.
        static let pinHold = "pq.pin.guarda"
        /// O rk.bio de antes da migracao para o formato pos-quantico (`BiometryBefore`), embrulhado pela mesma `kbio`: fica
        /// ate o rk.bio hibrido abrir num boot posterior. E um embrulho da RK: sai com os outros no apagar tudo.
        static let biometryBefore = "rk.bio.antes"
        /// As falhas passageiras da camada pos-quantica (o chip que nao respondia), uma por boot (`TransientRecord`). So
        /// acende a linha de Seguranca: nunca conta no teto nem mexe em slot.
        static let postQuantumTransient = "pq.passageiro"
        /// A criacao provada (quarta revisao de 08/12/2026): a versao do sistema em que uma chave ML-KEM desse tipo NASCEU e
        /// reabriu num boot posterior (o canario que nasceu e abriu na mesma versao, ou o registro novo de uma guarda). Com ela
        /// na versao de agora, um registro ja hibrido pode ser regravado hibrido direto; sem ela, e regravado no formato de
        /// antes e a migracao com a guarda o leva de volta ao novo.
        static let postQuantumCreation = "pq.criacao"
        static let postQuantumCreationBiometry = "pq.criacao.bio"
        /// O rk.and de antes da migracao para o formato pos-quantico (`HardenedBefore`): fica, com a geracao de antes da chave
        /// do PIN, ate o rk.and hibrido abrir num boot posterior. E um embrulho da RK: sai com os outros no apagar tudo.
        static let hardenedBefore = "rk.and.antes"
        /// A versao do sistema em que o `rk.bio.novo` preparado depois de um PIN nasceu (a chave ML-KEM dele). O preparo de
        /// outra versao nunca e promovido: sai, e o proximo PIN prepara outro.
        static let biometryStagedBorn = "rk.bio.novo.versao"
        /// A troca da RK pedida (1 byte): a limpeza da passphrase antiga regravou ou apagou um registro de carteira, e a versao
        /// de antes pode sobrar no armazenamento (`requestKeyRotation`). O proximo PIN que abre o app comeca a troca.
        static let rotationRequest = "rk.girar"
        /// O diario da troca da RK em andamento (`RotationJournal`): a RK nova cifrada pela de antes, e o que ja passou.
        static let rotationJournal = "rk.giro"
        /// Desde quando o diario existe: segundos desde 1970 (8 bytes) | a conferencia do diario (16). So para a linha de
        /// Seguranca (`keyRotationStalled`): nao decide nada. Com a conferencia de outro diario, e de uma troca anterior e nao
        /// vale.
        static let rotationSince = "rk.giro.desde"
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
        /// Formatos 4 e 5 (cofre pos-quantico, 06/12/2026): o 2 e o 3 com o embrulho hibrido (`HybridWrap`). So o ultimo byte
        /// muda. A versao anterior do app nao le nenhum dos dois: o registro dela devolve nil, e a tentativa volta sem contar
        /// (o `PINNotChecked`), em vez de ela tentar o embrulho novo como ECIES puro e ler o PIN certo como errado.
        static let hybridVersion: UInt8 = 4
        static let labeledHybridVersion: UInt8 = 5
        static let maxLabel = 64
        static let passwordInfo = Data("escalibur-wallet/v2/kpin.senha".utf8)
    }

    /// O registro de custo de um slot, nos cinco formatos. Nil: nao e nenhum deles.
    struct SlotRecord: Equatable {
        let salt: [UInt8]
        let kdf: KDFParameters
        /// 1: chave do aparelho sem senha. 2: chave do PIN com senha, achada pela etiqueta, ou pelo rotulo (formatos 3 e 5).
        let version: Int
        let label: Data?
        /// O embrulho do slot e hibrido (formatos 4 e 5).
        let hybrid: Bool

        init?(_ data: Data) {
            let bytes = [UInt8](data)
            switch bytes.count {
            case SlotFormat.legacyLength:
                version = 1
                label = nil
                hybrid = false
            case SlotFormat.length where bytes.last == SlotFormat.version || bytes.last == SlotFormat.hybridVersion:
                version = 2
                label = nil
                hybrid = bytes.last == SlotFormat.hybridVersion
            default:
                guard bytes.count > SlotFormat.length, bytes.last == SlotFormat.labeledVersion || bytes.last == SlotFormat.labeledHybridVersion else {
                    return nil
                }
                let size = Int(bytes[25])
                guard (1...SlotFormat.maxLabel).contains(size), bytes.count == 25 + 1 + size + 1 else { return nil }
                version = 2
                label = Data(bytes[26..<26 + size])
                hybrid = bytes.last == SlotFormat.labeledHybridVersion
            }
            salt = Array(bytes[0..<16])
            let memory = bytes[16..<20].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let passes = bytes[20..<24].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            kdf = KDFParameters(memoryKiB: memory, passes: passes, lanes: bytes[24])
        }

        /// Formato 2 sem rotulo; formato 3 com. Com o embrulho hibrido, o 4 e o 5.
        static func encode(salt: [UInt8], kdf: KDFParameters, label: Data?, hybrid: Bool) throws -> Data {
            var out = salt + kdf.memoryKiB.bigEndianByteArray + kdf.passes.bigEndianByteArray + [kdf.lanes]
            guard let label else { return Data(out + [hybrid ? SlotFormat.hybridVersion : SlotFormat.version]) }
            guard (1...SlotFormat.maxLabel).contains(label.count) else { throw Failure.storage }
            out.append(UInt8(label.count))
            out += [UInt8](label)
            out.append(hybrid ? SlotFormat.labeledHybridVersion : SlotFormat.labeledVersion)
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
    /// As quatro fontes abaixo perguntam ao servico de autenticacao do sistema, e muitas vezes com a trava do cofre na mao.
    /// As de producao tem prazo (`SystemAuthDeadline`, 2 s): sem resposta, devolvem o "nao se sabe" de cada uma (presente,
    /// `.ready`, `nil`), e a thread que ficou presa na pergunta e outra, sem trava nenhuma. Antes, um servico mudo prendia a
    /// trava, e todo destravar seguinte esperava atras (08/12/2026).
    ///
    /// O Face ID deste iPhone agora. Trocavel so nos testes, que rodam num Mac sem ele.
    var biometryAvailability: @Sendable () -> BiometryAvailability = { RootKeyVault.systemBiometryAvailability() }
    /// O Face ID para o modo reforcado e o hash do cadastro. Trocaveis so nos testes.
    var hardenedBiometryStatus: @Sendable () -> BiometryStatus = { RootKeyVault.systemBiometryStatus() }
    var hardenedDomainState: @Sendable () -> Data? = { RootKeyVault.biometryDomainState() }
    /// O servico de autenticacao esta sem responder (uma pergunta passou do prazo e ainda nao voltou): as respostas das fontes
    /// acima sao o "nao se sabe" do prazo, e nao uma resposta dele. Separa "nao respondeu" de "respondeu que nao ha" nos
    /// poucos pontos em que seguir sem saber abriria um caminho novo: ali a operacao recusa com "tente de novo"
    /// (`biometryUnavailable`), sem contar nem comecar relogio nenhum (quarta revisao de 08/12/2026). Trocavel so nos testes.
    #if canImport(LocalAuthentication)
    var authServiceSilent: @Sendable () -> Bool = { SystemAuthDeadline.shared.isWaitingOnService }
    #else
    /// No Android as fontes nao passam pelo prazo (a ponte responde na hora): nunca "sem resposta".
    var authServiceSilent: @Sendable () -> Bool = { false }
    #endif
    /// O hash do cadastro com "respondeu" no mesmo ato (`SystemAuthDeadline.readAnswered`): a de producao. Nil (os testes):
    /// as duas fontes separadas, `hardenedDomainState`/`biometryDomainSource` e `authServiceSilent`.
    var domainStateAnswer: (@Sendable () -> (state: Data?, answered: Bool))?
    /// O hash do cadastro de rostos para o slot do rosto do modo normal (`bio.estado`). Trocavel so nos testes.
    var biometryDomainSource: @Sendable () -> Data? = { RootKeyVault.biometryDomainState() }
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
        // O cofre dos testes (o unico com o custo fixo do PIN) nunca pergunta ao servico de autenticacao do sistema: no Mac ele
        // as vezes nao responde, e a pergunta, sincrona, prendia a suite inteira (08/12/2026). O teste que quer outro estado
        // troca estas quatro fontes; o app usa as do sistema.
        if pinParameters != nil {
            biometryAvailability = { .available }
            hardenedBiometryStatus = { .ready }
            hardenedDomainState = { nil }
            biometryDomainSource = { nil }
            authServiceSilent = { false }
        } else {
            domainStateAnswer = { RootKeyVault.answeredBiometryDomainState() }
        }
    }

    /// O hash do cadastro de rostos e se o servico respondeu, lidos de uma vez.
    private func domainReading(_ plain: @Sendable () -> Data?) -> (state: Data?, silent: Bool) {
        if let domainStateAnswer {
            let answer = domainStateAnswer()
            return (answer.state, !answer.answered)
        }
        let state = plain()
        return (state, state.map { _ in false } ?? authServiceSilent())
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
        // O cofre novo nasce no formato de antes (`postQuantumPlan` sem a marca do canario). O canario ja fica gravado: o
        // primeiro PIN certo depois de reiniciar o confere, e so entao o slot migra.
        tendPostQuantumCanaryLocked()
        notePostQuantumCommittedLocked()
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
    ///
    /// `opensApp`: so quem abre o app (`AppSession.unlock`, `Sessao.destrancar`), sem chave de indice em memoria. So ai a troca
    /// da RK comeca (com a marca `rk.girar`) e regrava os registros das carteiras e os metadados.
    public func unlock(pin: SecureBytes, opensApp: Bool = false) throws -> SecureBytes {
        lock.lock(); defer { lock.unlock() }
        return try unlockLocked(pin: pin, opensApp: opensApp)
    }

    /// `wipes` falso: o caminho da calculadora, em que o erro e mudo e nunca apaga (politica (ii) do
    /// adendo). Com `wipes` verdadeiro vale o limiar ativo, que o modo calculadora ligado pausa.
    /// `rotates` falso: abre o app mas a troca da RK so comeca depois (a calculadora, depois do rosto).
    /// `settles`: quem vai trocar o slot do PIN por outro registro logo em seguida (ligar o Super Security) pede um slot
    /// principal so, sem guarda: a guarda em andamento e desfeita aqui, com o PIN provado, e nenhuma nova comeca.
    private func unlockLocked(pin: SecureBytes, wipes: Bool = true, opensApp: Bool = false, rotates: Bool = true, settles: Bool = false) throws -> SecureBytes {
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

        // PIN sem forma (envio duplo com o buffer vazio, ou letras num slot de numeros) nunca gasta tentativa.
        guard pinSlotsAccept(pin, main: main, pending: pending) else { throw Failure.malformedPIN }
        let record = try rebasedAttemptsLocked()
        let waiting = record.remaining()
        guard waiting <= 0 else { throw Failure.throttled(seconds: waiting) }

        let next = AttemptRecord.after(failures: record.failures + 1)
        do { try store.update(next.encoded, account: Account.attempts) } catch { throw Failure.storage }

        // A guarda do slot de antes (`PINHold`): com ela e os dois slots, os dois tem o mesmo PIN, e o novo e tentado primeiro.
        // A tentativa ja foi contada, uma vez, logo acima: os dois slots sao conferidos com o mesmo PIN, dentro dela.
        let hold = readPINHoldLocked()
        var guarded: PINHold?
        if case .held(let found) = hold, main == .present, pending == .present { guarded = found }
        var candidates = [main == .present ? "" : nil, pending == .present ? Account.pendingSuffix : nil].compactMap { $0 }
        if let guarded {
            // Quem pede um slot so (`settles`) fica com o de antes, se ele abrir.
            candidates = settles ? [guarded.candidate.fallbackSuffix, guarded.candidate.suffix] : [guarded.candidate.suffix, guarded.candidate.fallbackSuffix]
        }
        var opened: (rk: SecureBytes, suffix: String)?
        // Se algum slot avaliou o PIN nesta tentativa: so sem nenhuma avaliacao a tentativa volta. Antes, o principal recusava
        // o PIN e o pendente quebrado (registro ilegivel, chave que falta) devolvia a tentativa: com os dois slots, todo PIN
        // errado era conferido no principal e saia de graca, sem escada e sem apagar (lote 3, revisao 1, N1).
        var evaluated = false
        var unchecked = false
        // Com a guarda: o que cada slot que nao abriu respondeu, para o desfecho dela (so vale com o outro slot aberto, que e
        // a prova de que o PIN esta certo).
        var refusedSlots: Set<String> = []
        var provenSlots: Set<String> = []
        var otherError: Error?
        for suffix in candidates where opened == nil {
            do {
                opened = (try readPINSlot(pin: pin, suffix: suffix, tidy: suffix.isEmpty), suffix)
            } catch Failure.wrongPIN {
                evaluated = true
                refusedSlots.insert(suffix)
            } catch let error as PINNotChecked {
                unchecked = true
                if error.proven { provenSlots.insert(suffix) }
            } catch {
                // Sem a guarda, como sempre: o erro sobe na hora. Com ela, o outro slot ainda e tentado: o novo que falha por
                // um erro qualquer nunca pode esconder o de antes, que abre.
                guard guarded != nil else { throw error }
                if otherError == nil { otherError = error }
            }
        }

        if opened == nil, unchecked, !evaluated {
            // O chaveiro trancou antes de conferir, ou nenhum slot chegou a avaliar: nada foi chutado, nem conta para o
            // apagar. O contador volta ao de antes, agora ou na proxima gravacao dele.
            refundAttemptLocked(to: record, counted: next)
            throw Failure.storage
        }
        // Com a guarda, nenhum slot avaliou o PIN e um deles falhou por outro erro: o erro sobe, e a tentativa fica contada,
        // como sem a guarda.
        if opened == nil, !evaluated, let otherError { throw otherError }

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
        // O canario entre boots, antes de qualquer migracao desta abertura: provado agora, a migracao do slot ja comeca logo
        // abaixo (com a guarda do slot de antes).
        tendPostQuantumCanaryLocked()
        // Com a troca da RK em andamento, o slot que ainda abre a RK de antes da a nova (`resolveRootLocked`).
        var rk = try resolveRootLocked(opened.rk, opensApp: opensApp)
        // Um rk.and ao lado do rk.pin e uma transicao que nao chegou ao fim (ligar
        // interrompido antes do commit, ou desligar interrompido depois do rk.pin gravado).
        // O PIN acabou de provar o slot do modo normal: o rk.and sai.
        if store.probe(Account.rootHardened) == .present { discardHardenedLocked() }
        // A troca da RK com os dados ja na nova e o diario ainda sem o passo `data`: nenhum slot e regravado neste destravar
        // (nem a promocao, nem a migracao de formato), e nada disso conta falha. O proximo, com o passo anotado, faz.
        let held = rotationHoldsSlotsLocked(rk)
        settlePINSlotsLocked(rk: rk, pin: pin, opened: opened.suffix, main: main, pending: pending, hold: hold,
                             refused: refusedSlots, proven: provenSlots, held: held, settles: settles)
        // Tambem quando a migracao falhou: a chave do aparelho antiga sai assim que o principal no formato 2 for o unico slot.
        dropLegacyKeyIfDone()
        notePostQuantumCommittedLocked()
        // Abrindo o app: a troca da RK pedida comeca aqui, e o que ja comecou avanca (o slot do PIN, com o PIN na mao).
        if opensApp, rotates { rk = try rotateOnOpenLocked(rk: rk, pin: pin, hardenedReason: nil, sameEnrollment: false) }
        // iPhone: com o Face ID ligado, o rk.bio.novo ja sai daqui, sem rosto, e o proximo rosto o confere.
        stageBiometryUpgradeLocked(rk: rk)
        return rk
    }

    /// O que sobra do destravar depois de o PIN abrir um slot: a guarda do slot de antes (`PINHold`), a troca de PIN
    /// interrompida, a promocao, e a migracao do formato. Nunca lanca: tudo aqui e melhor esforco, e o slot que abriu continua
    /// abrindo em qualquer falha. Invariante: um slot so sai quando o OUTRO acabou de abrir neste destravar, com este PIN.
    ///
    /// - `opened`: o sufixo do slot que abriu. `main` e `pending`: o que existia antes de abrir.
    /// - `refused`: os slots que recusaram o PIN. `proven`: os que aceitaram o PIN e nao abriram por dentro (`pinProven`).
    /// - `held`: a troca da RK espera o passo `data`: nenhum slot e regravado, e a guarda fica como esta.
    private func settlePINSlotsLocked(rk: SecureBytes, pin: SecureBytes, opened: String, main: ItemState, pending: ItemState,
                                      hold: PINHoldState, refused: Set<String>, proven: Set<String>, held: Bool, settles: Bool) {
        var main = main
        var pending = pending
        switch hold {
        case .unknown:
            // O chaveiro nao soube dizer se ha guarda: nenhum slot sai nem e regravado neste destravar.
            return
        case .none:
            break
        case .held(let guarded):
            guard !held else { return }
            let candidate = guarded.candidate.suffix
            let fallback = guarded.candidate.fallbackSuffix
            if main != .present || pending != .present {
                // Sobrou um slot so (a queda entre dois passos da guarda): ela nao tem mais o que guardar, e o que abriu segue.
                // O que a queda deixou da posicao que ja saiu (o registro, o tamanho, a chave do pendente) sai tambem.
                guard dropPINHoldLocked() else { return }
                if main == .absent { _ = dropPINSlotLocked(suffix: "") }
                if pending == .absent { _ = dropPINSlotLocked(suffix: Account.pendingSuffix) }
            } else if settles {
                // Quem pede um slot so: com o de antes aberto (tentado primeiro), o novo, sem prova, sai. Se o de antes nao
                // abriu, nada sai: quem pediu recusa, e o destravar de sempre decide a guarda.
                guard opened == fallback, dropPINSlotLocked(suffix: candidate), dropPINHoldLocked() else { return }
            } else if opened == candidate {
                guard guarded.isFromEarlierBoot(than: bootClock()) else {
                    // O mesmo boot, ou sem como saber: nada se prova. O novo existe neste instante, e so um reinicio depois
                    // daqui o prova.
                    restampPINHoldLocked(guarded)
                    return
                }
                // O novo abriu num boot posterior ao que o gravou, com certeza: o de antes sai. O ponto sem volta da guarda.
                guard dropPINSlotLocked(suffix: fallback), dropPINHoldLocked() else { return }
                clearPostQuantumFailures(.pin)
                clearPostQuantumTransientLocked()
                // O slot novo nasceu numa versao do sistema e reabriu num boot posterior: se ainda e a de agora, a criacao
                // esta provada nela.
                if !guarded.born.isEmpty, guarded.born == creationStamp { notePostQuantumCreationLocked(.usage) }
            } else {
                // O de antes abriu (o PIN esta certo) e o novo, tentado antes dele, nao.
                let broken: Bool
                if refused.contains(candidate) {
                    // O novo recusou o PIN que o de antes aceitou: os dois nasceram do mesmo PIN, entao o novo nao serve.
                    broken = true
                } else if proven.contains(candidate) {
                    // A P-256 do novo aceitou o PIN e a camada pos-quantica nao abriu. Com o chip respondendo agora (uma chave
                    // de teste que nasce e abre), e o embrulho que nao reabre; sem o chip, pode ser passageiro: nada muda nem
                    // conta no teto, o proximo destravar confere de novo, e so a linha de Seguranca acende se isso se repetir
                    // em tres boots (`notePostQuantumTransientLocked`).
                    // Com o interruptor da migracao desligado, a sonda nao cria chave nenhuma: o novo que nao abre sai ja.
                    if postQuantumMigrates {
                        guard postQuantumRespondsLocked() else {
                            notePostQuantumTransientLocked()
                            return
                        }
                    }
                    broken = true
                } else {
                    // Qualquer outra falha (a chave que falta, o registro que nao se le, um erro do chip que nao se
                    // classifica): conta no teto da migracao, e so no teto o novo sai.
                    countPostQuantumFailure(.pin)
                    guard postQuantumCapped(.pin) else { return }
                    broken = false
                }
                if broken {
                    // Uma falha so nunca e definitiva (terceira revisao de 08/12/2026): na primeira, a guarda so anota, e
                    // nada sai. A definitiva e a segunda, em outro destravar, com a anotacao ja gravada.
                    guard guarded.faltered || !postQuantumMigrates else {
                        notePINHoldFalteredLocked(guarded)
                        return
                    }
                    // A marca da falha antes de o novo sair: a queda entre os dois passos nao deixa a migracao tentar de novo.
                    notePINHoldFailureLocked()
                }
                guard dropPINSlotLocked(suffix: candidate), dropPINHoldLocked() else { return }
            }
            main = store.probe(Account.rootByPIN)
            pending = store.probe(Account.rootByPIN + Account.pendingSuffix)
            guard main != .unknown, pending != .unknown else { return }
        }

        if pending == .present {
            if opened.isEmpty {
                // O PIN de antes de uma troca interrompida abriu o principal: a troca e desfeita.
                deleteSlot(suffix: Account.pendingSuffix)
            } else if held || settles {
                // Nada a regravar agora. Quem pediu um slot so (`settles`) promove depois da sua propria conferencia (o
                // rosto de ligar o Super Security): antes, a promocao rodava aqui, so com o PIN.
            } else if main == .present {
                // A troca de PIN que parou depois de o PIN novo abrir: o principal ainda e o do PIN de antes, e sai. So com
                // o principal tendo RECUSADO este PIN: o principal que nem foi conferido (o chaveiro que nao leu, a chave que
                // nao avaliou) pode ser o da guarda que perdeu a marca, com o mesmo PIN, e fica para o proximo destravar.
                if refused.contains("") { try? promotePendingLocked(rk: rk, pin: pin) }
            } else if !guardsPINPromotionLocked() {
                // A promocao onde a guarda nao vale (o Android, o formato de antes).
                try? promotePendingLocked(rk: rk, pin: pin)
            } else if !pinHoldStopped, !rotationBlocksPINHoldLocked(rk) {
                // O pendente e o unico slot e e hibrido, num aparelho que exige a prova entre boots: o principal novo nasce
                // ao lado dele, e o pendente so sai depois de o principal abrir num boot posterior.
                startPromotionHoldLocked(rk: rk, pin: pin)
            }
        }
        // Slot no formato 1: passa para o 2 agora que o PIN certo esta na mao. Falha aqui
        // nao tranca ninguem: antes do ponto sem volta o slot antigo continua o unico.
        // O de antes do cofre pos-quantico vai para o hibrido em silencio (a P-256 do PIN continua a de fora, sem pedido
        // nenhum). Falhou, fica o de antes, e o proximo PIN certo tenta de novo.
        // A migracao pos-quantica tem teto: 3 falhas na mesma versao do sistema param de tentar (cada uma custa Argon2).
        // No iPhone, so depois de o canario abrir em outro boot (`sealsHybrid`), e com a guarda do slot de antes
        // (`startMigrationHoldLocked`): o slot de antes nao sai neste destravar.
        if held || settles {
            // Nada a regravar agora.
        } else if slotVersion(suffix: "") == 1 {
            try? migrateLocked(rk: rk, pin: pin)
        } else if pinSlotNeedsUpgrade, !postQuantumCapped(.pin) {
            if wrapper.postQuantumNeedsBootProof {
                if !pinHoldStopped, !rotationBlocksPINHoldLocked(rk) { startMigrationHoldLocked(rk: rk, pin: pin) }
            } else {
                do {
                    try replacePINLocked(rk: rk, newPIN: pin)
                    clearPostQuantumFailures(.pin)
                } catch {
                    countPostQuantumFailure(.pin)
                }
            }
        }
    }

    /// O slot principal do PIN no formato de antes do cofre pos-quantico, sem troca pendente, num aparelho que grava o novo.
    var pinSlotNeedsUpgrade: Bool {
        guard sealsHybrid(.pin), store.probe(Account.rootByPIN + Account.pendingSuffix) == .absent,
              let data = try? store.read(Account.pinKDF, context: nil), let record = SlotRecord(data) else { return false }
        return record.version == 2 && !record.hybrid
    }

    /// O slot do PIN (principal) e hibrido, para os testes e a tela. So le.
    func slotIsHybrid(suffix: String) -> Bool {
        guard let data = try? store.read(Account.pinKDF + suffix, context: nil) else { return false }
        return SlotRecord(data)?.hybrid ?? false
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
            return record.header.pinLength == 0 ? [PINPolicy.digits] : [Int(record.header.pinLength)]
        case .normal: break
        }
        var lengths = Set<Int>()
        for suffix in ["", Account.pendingSuffix] {
            switch store.probe(Account.rootByPIN + suffix) {
            case .absent: continue
            case .unknown: return Set(PINPolicy.lengths)
            case .present:
                guard let length = slotLength(suffix: suffix) else { return Set(PINPolicy.lengths) }
                if length > 0 { lengths.insert(length) }
            }
        }
        return lengths.isEmpty ? [PINPolicy.digits] : lengths
    }

    /// O PIN gravado e um codigo com letras e numeros (algum slot em vigor, ou o rk.and): a tela mostra o campo de texto com
    /// o Safe Keyboard, e nao o teclado de numeros. Com uma troca interrompida entre os dois tipos, verdadeiro: o campo de
    /// texto aceita os dois. O chaveiro que nao responde: falso (a tela rele no primeiro toque).
    public var pinIsPasscode: Bool {
        switch securityMode {
        case .unknown: return false
        case .hardened: return (try? readHardened())?.header.pinLength == 0
        case .normal:
            return ["", Account.pendingSuffix].contains { store.probe(Account.rootByPIN + $0) == .present && slotLength(suffix: $0) == 0 }
        }
    }

    /// O que foi digitado tem a forma de algum slot do PIN presente (o tamanho que o chaveiro nao sabe dizer aceita as duas).
    private func pinSlotsAccept(_ pin: SecureBytes, main: ItemState, pending: ItemState) -> Bool {
        [(main, ""), (pending, Account.pendingSuffix)].contains { state, suffix in
            guard state == .present else { return false }
            guard let length = slotLength(suffix: suffix) else { return Self.isWellFormed(pin) }
            return length == 0 ? Self.isPasscode(pin) : Self.isDigitPIN(pin)
        }
    }

    private func slotLength(suffix: String) -> Int? {
        switch store.probe(Account.pinLength + suffix) {
        case .absent: return PINPolicy.digits
        case .unknown: return nil
        case .present:
            guard let data = try? store.read(Account.pinLength + suffix, context: nil), data.count == 1,
                  data[0] == 0 || PINPolicy.lengths.contains(Int(data[0])) else { return nil }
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
    ///
    /// `upgradeReason`: so ao abrir o app. Com o rk.bio no formato de antes do cofre pos-quantico, a RK recem-aberta vai para o
    /// novo, conferida na hora com mais um pedido de biometria com este texto (uma vez so; no Android, dois: a chave AES nova
    /// pede a biometria tambem para cifrar). Recusado ou falhou, fica o de antes, que continua abrindo, e a proxima abertura
    /// tenta de novo.
    /// `opensApp`: abrir o app pelo rosto. Com a troca da RK em andamento e os dados ainda na de antes (uma queda no meio), so
    /// ai eles passam para a nova; nos outros usos, recusa (`storage`) ate o app abrir.
    public func unlockWithBiometry(reason: String, upgradeReason: String? = nil, opensApp: Bool = false) throws -> SecureBytes {
        lock.lock(); defer { lock.unlock() }
        let rk = try unlockWithBiometryLocked(reason: reason, opensApp: opensApp)
        if let upgradeReason { upgradeBiometryAfterFaceLocked(rk: rk, reason: upgradeReason, immediate: true) }
        return rk
    }

    /// Depois de um rosto que abriu a RK: a migracao do rk.bio, uma tentativa por abertura. Se este mesmo rosto ja conferiu um
    /// rk.bio.novo (`stagedCheckedThisFace`), nada mais: nunca um segundo pedido por isso.
    /// - `immediate` (abrir o app pelo rosto, decisao 3 do dono): o embrulho novo conferido na hora, com um pedido a mais.
    /// - Senao, no iPhone, o rk.bio.novo e gravado sem pedir nada e o proximo rosto o confere; no Android, que pede a biometria
    ///   para embrulhar, sempre na hora (so chamado onde o fluxo ja pediu a digital).
    private func upgradeBiometryAfterFaceLocked(rk: SecureBytes, reason: String, immediate: Bool) {
        if stagedCheckedThisFace {
            stagedCheckedThisFace = false
            return
        }
        if immediate || wrapper.biometryWrapAsksFace {
            upgradeBiometryLocked(rk: rk, reason: reason)
        } else {
            stageBiometryUpgradeLocked(rk: rk)
        }
    }

    /// O rosto de agora conferiu (ou tentou conferir) um rk.bio.novo gravado depois de um PIN.
    private var stagedCheckedThisFace = false

    private struct UpgradeCheckFailed: Error {}

    private static func isCancellation(_ error: Error) -> Bool {
        (error as? EnclaveError) == .cancelled || (error as? Failure) == .cancelled || (error as? Failure).map {
            if case .biometryNotConfirmed = $0 { return true }
            return false
        } == true
    }

    /// O rk.bio do formato de antes para o novo (docs/cofre-pos-quantico.md §5), com a RK aberta:
    /// 1. o embrulho novo vai para `rk.bio.novo` (no Android, com a chave AES nova, ao lado da RSA que abre o rk.bio de agora);
    /// 2. e conferido na hora, abrindo com o rosto (o pedido a mais): o formato so de ECIES fica o minimo no aparelho;
    /// 3. o ponto sem volta e o `update` do rk.bio, e o que ficou gravado decide; so entao a chave de antes sai.
    /// Antes do passo 3 qualquer falha deixa o rk.bio como estava, e o preparo sai. Uma queda no meio deixa o `rk.bio.novo`,
    /// que a proxima abertura apaga antes de tentar de novo. Nunca conta tentativa nem mexe no hash do cadastro.
    private func upgradeBiometryLocked(rk: SecureBytes, reason: String) {
        let staged = Account.rootByBiometry + Account.pendingSuffix
        guard securityMode == .normal, !rotationHoldsSlotsLocked(rk), let current = try? store.read(Account.rootByBiometry, context: nil) else { return }
        // Com o rk.bio de antes guardado, nada e regravado aqui: o proximo rosto num boot posterior decide.
        guard store.probe(Account.biometryBefore) == .absent else { return }
        if wrapper.isUpgraded(current, slot: .biometry) {
            // Ja migrado: o que sobrou de uma queda sai, e a chave de antes tambem (no Android, a RSA; idempotente).
            if store.probe(staged) != .absent { try? store.delete(staged) }
            wrapper.finishUpgrade(.biometry)
            rewrapBiometryForRotationLocked(rk: rk, reason: reason)
            return
        }
        guard sealsHybrid(.biometry), !postQuantumCapped(.biometry), !biometryGuardWaitsRotationLocked else {
            rewrapBiometryForRotationLocked(rk: rk, reason: reason)
            return
        }
        try? store.delete(staged)
        guard store.probe(staged) == .absent else { return }

        /// O embrulho novo em `rk.bio.novo`, aberto de novo com a biometria. A conferencia que falha por um erro que nao e o
        /// rosto: `UpgradeCheckFailed` (no Android, a AES do StrongBox que nao abre: uma chance no TEE).
        func attempt() throws {
            let fresh = try wrapper.wrap(rk, slot: .biometry, reason: reason, postQuantum: true)
            guard wrapper.isUpgraded(fresh, slot: .biometry) else { throw Failure.storage }
            try? store.delete(staged)
            try store.add(fresh, account: staged, protection: .standard, context: nil)
            let check: SecureBytes
            do {
                check = try wrapper.unwrap(fresh, slot: .biometry, reason: reason)
            } catch {
                if Self.isCancellation(error) { throw error }
                throw UpgradeCheckFailed()
            }
            defer { check.wipe() }
            guard Hash.constantTimeEqual(check, rk) else { throw Failure.storage }
            // O de antes fica guardado antes de o novo tomar o lugar dele (onde a prova entre boots vale).
            try keepBiometryBeforeLocked(current, born: creationStamp)
            try? store.update(fresh, account: Account.rootByBiometry)
            guard let stored = try? store.read(Account.rootByBiometry, context: nil), stored == fresh else { throw Failure.storage }
        }

        do {
            try wrapper.prepareUpgrade(.biometry)
            do {
                try attempt()
            } catch let error where error is UpgradeCheckFailed && wrapper.fallBackUpgradeKey(.biometry) {
                try attempt()
            }
        } catch {
            try? store.delete(staged)
            // O rk.bio que ficou gravado decide: no formato novo (o update passou e a leitura falhou), a chave nova fica.
            if let now = try? store.read(Account.rootByBiometry, context: nil), wrapper.isUpgraded(now, slot: .biometry) {
                wrapper.finishUpgrade(.biometry)
                clearPostQuantumFailures(.biometry)
                notePostQuantumCommittedLocked()
                return
            } else if (try? store.read(Account.rootByBiometry, context: nil)) != nil {
                wrapper.abandonUpgrade(.biometry)
                // O rk.bio ficou o de antes: o guardado nao tem mais o que guardar.
                try? store.delete(Account.biometryBefore)
            }
            // O rosto recusado nao conta para o teto: o dono so nao quis agora.
            if !Self.isCancellation(error) { countPostQuantumFailure(.biometry) }
            return
        }
        try? store.delete(staged)
        wrapper.finishUpgrade(.biometry)
        clearPostQuantumFailures(.biometry)
        notePostQuantumCommittedLocked()
        // O rk.bio novo embrulha esta RK: com a troca em andamento, ele ja e o da RK nova.
        markRotationLocked(.biometry, rk: rk)
    }

    /// A troca da RK, no rk.bio que ja esta no formato de hoje (ou num aparelho que nao migra): o embrulho da RK nova vai para
    /// o `rk.bio.novo`, e conferido abrindo com o rosto, e so entao vira o rk.bio (o `update`, ponto sem volta deste slot). A
    /// mesma chave do rosto: nenhuma chave nasce nem sai, e a queda em qualquer ponto deixa o rk.bio de antes, que o diario
    /// leva a RK nova, ou o novo. No Android pede a biometria duas vezes (embrulhar e conferir); no iPhone, uma.
    private func rewrapBiometryForRotationLocked(rk: SecureBytes, reason: String) {
        guard rotationPendingLocked(.biometry, rk: rk), securityMode == .normal, store.probe(Account.rootByBiometry) == .present,
              store.probe(Account.biometryBefore) == .absent else { return }
        let staged = Account.rootByBiometry + Account.pendingSuffix
        try? store.delete(staged)
        guard store.probe(staged) == .absent else { return }
        do {
            let fresh = try wrapper.wrap(rk, slot: .biometry, reason: reason, postQuantum: postQuantumPlan(.biometry))
            try store.add(fresh, account: staged, protection: .standard, context: nil)
            let check = try wrapper.unwrap(fresh, slot: .biometry, reason: reason)
            defer { check.wipe() }
            guard Hash.constantTimeEqual(check, rk) else { throw Failure.storage }
            try? store.update(fresh, account: Account.rootByBiometry)
            guard let stored = try? store.read(Account.rootByBiometry, context: nil), stored == fresh else { throw Failure.storage }
        } catch {
            try? store.delete(staged)
            return
        }
        try? store.delete(staged)
        markRotationLocked(.biometry, rk: rk)
        notePostQuantumCommittedLocked()
    }

    /// iPhone, depois de um PIN certo com o Face ID ligado: o embrulho novo do rk.bio no `rk.bio.novo`, sem pedir nada (no
    /// iPhone o embrulho so usa a chave publica). O proximo rosto, por qualquer caminho, abre os dois na mesma sessao e so entao
    /// troca (`confirmStagedBiometryLocked`). No Android o embrulho pede a biometria: so onde o fluxo ja a pede.
    ///
    /// Com a troca da RK em andamento, o mesmo caminho leva o rk.bio para a RK nova (no formato de hoje), mesmo ja migrado.
    private func stageBiometryUpgradeLocked(rk: SecureBytes) {
        guard !wrapper.biometryWrapAsksFace, securityMode == .normal, store.probe(Account.biometryBefore) == .absent else { return }
        let rotation = rotationPendingLocked(.biometry, rk: rk)
        guard rotation || (sealsHybrid(.biometry) && !postQuantumCapped(.biometry) && !rotationHoldsSlotsLocked(rk)
                           && !biometryGuardWaitsRotationLocked) else { return }
        let staged = Account.rootByBiometry + Account.pendingSuffix
        guard store.probe(staged) == .absent, let current = try? store.read(Account.rootByBiometry, context: nil),
              rotation || !wrapper.isUpgraded(current, slot: .biometry), wrapper.probeKey(.biometry) == .present else { return }
        do {
            let fresh = try wrapper.wrap(rk, slot: .biometry, reason: "", postQuantum: rotation ? postQuantumPlan(.biometry) : true)
            // A versao do sistema em que este preparo nasceu, gravada antes dele: sem ela, ele nunca e promovido.
            try? store.delete(Account.biometryStagedBorn)
            try store.add(creationStamp, account: Account.biometryStagedBorn, protection: .standard, context: nil)
            try store.add(fresh, account: staged, protection: .standard, context: nil)
        } catch {
            try? store.delete(staged)
            if !rotation { countPostQuantumFailure(.biometry) }
        }
    }

    /// O rk.bio.novo gravado depois de um PIN, conferido pelo rosto que acabou de abrir o rk.bio, na mesma sessao e sem
    /// interface (`unwrap(_:slot:reason:watching:with:)`): abriu a mesma RK, ele vira o rk.bio. Senao sai, e a falha conta.
    private func confirmStagedBiometryLocked(rk: SecureBytes, seen: WatchResult) {
        let staged = Account.rootByBiometry + Account.pendingSuffix
        stagedCheckedThisFace = true
        guard case .opened(let other) = seen else {
            try? store.delete(staged)
            countPostQuantumFailure(.biometry)
            return
        }
        let same = Hash.constantTimeEqual(other, rk)
        other.wipe()
        guard same, let fresh = try? store.read(Account.rootByBiometry + Account.pendingSuffix, context: nil) else {
            try? store.delete(staged)
            countPostQuantumFailure(.biometry)
            return
        }
        // O preparo hibrido so vira o rk.bio com o formato novo liberado AGORA para o rosto (`sealsHybrid`: o canario provado
        // nesta versao do sistema, ou um rk.bio ja hibrido). O que foi preparado antes de uma atualizacao do sistema, com a
        // prova so da versao de antes, sai sem contar falha (nada falhou), e o canario desta versao prova primeiro (revisao de
        // 08/12/2026: antes ele era promovido sem prova valida na versao nova). O mesmo com a troca da RK esperando os dados
        // (`rotationHoldsSlotsLocked`): nenhum slot vai para a RK nova antes de o diario saber deles.
        if (HybridWrap.isHybrid(fresh) && !sealsHybrid(.biometry)) || rotationHoldsSlotsLocked(rk) {
            try? store.delete(staged)
            return
        }
        // O da troca da RK num aparelho que nao grava o formato novo (ou que ainda nao provou o canario do rosto) fica no
        // formato de agora.
        // O da troca da RK tambem quando o plano manda o formato de antes (a criacao ainda sem prova nesta versao).
        guard wrapper.isUpgraded(fresh, slot: .biometry) || !sealsHybrid(.biometry) || rotationPendingLocked(.biometry, rk: rk) else {
            try? store.delete(staged)
            countPostQuantumFailure(.biometry)
            return
        }
        // O hibrido que vai tomar o lugar do rk.bio de antes: o de antes fica guardado primeiro. Sem conseguir guardar (ou com
        // a troca da RK em andamento), o preparo sai sem contar falha, e o proximo PIN prepara de novo.
        if HybridWrap.isHybrid(fresh), let current = try? store.read(Account.rootByBiometry, context: nil), !HybridWrap.isHybrid(current) {
            // So o preparo que nasceu nesta versao do sistema (conferido de novo aqui, pela versao gravada ao lado dele).
            let born = ((try? store.read(Account.biometryStagedBorn, context: nil)) ?? nil) ?? Data()
            guard !wrapper.postQuantumNeedsBootProof || born == creationStamp, (try? keepBiometryBeforeLocked(current, born: born)) != nil else {
                try? store.delete(staged)
                return
            }
        }
        try? store.update(fresh, account: Account.rootByBiometry)
        guard let stored = try? store.read(Account.rootByBiometry, context: nil), stored == fresh else {
            // O update nao passou: o rk.bio de antes continua o que abre.
            try? store.delete(staged)
            try? store.delete(Account.biometryBefore)
            countPostQuantumFailure(.biometry)
            return
        }
        try? store.delete(staged)
        wrapper.finishUpgrade(.biometry)
        clearPostQuantumFailures(.biometry)
        notePostQuantumCommittedLocked()
        markRotationLocked(.biometry, rk: rk)
    }

    /// O rk.bio esta no formato que este aparelho grava hoje. Para os testes e a tela. So le.
    var biometrySlotIsUpgraded: Bool? {
        guard let blob = try? store.read(Account.rootByBiometry, context: nil) else { return nil }
        return wrapper.isUpgraded(blob, slot: .biometry)
    }

    /// Sob a trava: uma varredura do modo reforcado rodando ao lado de uma troca de PIN
    /// apagaria a geracao nova da chave do PIN (revisao do modo reforcado, M2). No
    /// reforcado so recusa; quem varre e `rebaseAttempts` e `unlockHardened`, sob a trava.
    private func unlockWithBiometryLocked(reason: String, opensApp: Bool = false) throws -> SecureBytes {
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
        stagedCheckedThisFace = false
        // A guarda do rk.bio de antes: com ele guardado, este rosto abre por ele, e o hibrido e conferido na mesma sessao.
        let before = usableBiometryBeforeLocked(current: blob)
        let guardedFace = before.map { _ in true } ?? false
        // O rk.bio.novo gravado depois de um PIN (iPhone): conferido por este mesmo rosto, sem segundo pedido.
        let stagedAccount = Account.rootByBiometry + Account.pendingSuffix
        var staged = !guardedFace && !wrapper.biometryWrapAsksFace
            && (!wrapper.isUpgraded(blob, slot: .biometry) || rotationPendingLocked(.biometry, rk: nil))
            ? (try? store.read(stagedAccount, context: nil)) ?? nil : nil
        // O preparo que nasceu em outra versao do sistema (ou sem a versao gravada) nao e conferido nem promovido: sai, sem
        // contar falha, e o proximo PIN prepara outro nesta versao (quinta revisao de 08/12/2026: promovido, a chave criada na
        // versao de antes passava por criada na de agora).
        if wrapper.postQuantumNeedsBootProof, staged.map({ _ in true }) ?? false,
           ((try? store.read(Account.biometryStagedBorn, context: nil)) ?? nil) != creationStamp {
            try? store.delete(stagedAccount)
            staged = nil
        }
        // O canario do rosto que ja atravessou um reinicio: aberto por este mesmo rosto, na mesma sessao e sem pedido a mais
        // (a chave ML-KEM dele pede o rosto, e nao da para conferir em silencio). Com um rk.bio.novo a conferir, fica para o
        // proximo rosto.
        // Sem rk.bio.novo a conferir. (Escrito sem comparar o dado: a regra do verificador le a comparacao direta como
        // comparacao de segredo.)
        let nothingStaged = staged.map { _ in false } ?? true
        let canary = nothingStaged && !guardedFace ? dueBiometryCanaryLocked() : nil
        let raw: SecureBytes
        var seen: WatchResult?
        var hybridOpened = false
        do {
            if let before {
                let pair = try wrapper.unwrap(before.blob, slot: .biometry, reason: reason, watching: blob, with: .biometry)
                raw = pair.0
                if case .opened(let other) = pair.1 {
                    hybridOpened = Hash.constantTimeEqual(other, raw)
                    other.wipe()
                }
            } else if let watch = staged ?? canary?.blob {
                let pair = try wrapper.unwrap(blob, slot: .biometry, reason: reason, watching: watch, with: .biometry)
                raw = pair.0
                seen = pair.1
            } else {
                raw = try wrapper.unwrap(blob, slot: .biometry, reason: reason)
            }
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
        // Com a troca da RK em andamento, o rk.bio de antes da a RK nova.
        let rk: SecureBytes
        do {
            rk = try resolveRootLocked(raw, opensApp: opensApp)
        } catch {
            if case .opened(let other)? = seen { other.wipe() }
            throw error
        }
        if let before { settleBiometryBeforeLocked(before, hybridOpened: hybridOpened) }
        if let seen {
            if let canary, nothingStaged {
                settleBiometryCanaryLocked(canary, seen: seen)
            } else {
                confirmStagedBiometryLocked(rk: rk, seen: seen)
            }
        }
        // O dono abriu com o rosto: um "Esqueci o PIN" pedido antes perde a validade.
        try? store.delete(Account.forgotPIN)
        // O contador de PIN nao zera aqui: quem apresenta o rosto do dono a forca nao
        // ganha chutes de PIN de graca a cada Face ID (auditoria 2, B4). So o PIN certo zera.
        // A ancora do boot acompanha a oscilacao do kern.boottime: ainda e o mesmo boot
        // (conferido acima), so com o instante lido agora.
        recordPINThisBoot()
        tendPostQuantumCanaryLocked()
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

    /// `settles`: o destravar pelo PIN deixa um slot principal so, sem guarda (`unlockLocked`).
    private func unlockWithPINAndBiometryLocked(pin: SecureBytes, reason: String, settles: Bool = false) throws -> SecureBytes {
        try checkPINAndBiometryAllowed()
        let slot = store.probe(Account.rootByBiometry)
        guard slot != .unknown else { throw Failure.storage }

        let rk = try unlockLocked(pin: pin, settles: settles)
        guard slot == .present else { return rk }
        do {
            // Face ID indisponivel agora nao e Face ID perdido: nada e apagado, e isto recusa
            // (revisao do A1: uma falha passageira, ou o Espelhamento, derrubava o slot).
            if biometryAvailability() == .gone { throw Failure.biometryUnavailable }
            let check = try unlockWithBiometryLocked(reason: reason)
            defer { check.wipe() }
            guard Hash.constantTimeEqual(check, rk) else { throw Failure.storage }
        } catch {
            rk.wipe()
            throw error
        }
        // A migracao do rk.bio (revisoes do cofre pos-quantico): no iPhone, o rk.bio.novo que o PIN gravou acabou de ser
        // conferido por este rosto, ou e gravado agora para o proximo; no Android, que pede a biometria para embrulhar, aqui,
        // onde o fluxo ja pediu a digital.
        upgradeBiometryAfterFaceLocked(rk: rk, reason: reason, immediate: false)
        return rk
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
    ///
    /// Uma secao so, sob a trava do cofre: o PIN abre a RK e o Face ID e ligado sem soltar a trava no meio (pentest final,
    /// 07/12/2026). Antes eram dois passos soltos (`unlock(pin:)` e depois ligar com a RK), e uma troca de PIN, do modo ou da
    /// RK cabia entre os dois. O PIN conta tentativa como em `unlock`.
    public func enableBiometry(pin: SecureBytes, reason: String = "") throws {
        lock.lock(); defer { lock.unlock() }
        let rk = try unlockLocked(pin: pin)
        defer { rk.wipe() }
        try enableBiometryLocked(rk: rk, reason: reason)
    }

    /// So para os testes do Kit, com a RK que o teste ja tem na mao: a mesma secao, sob a trava. Os apps usam a de cima.
    func enableBiometry(rk: SecureBytes, reason: String = "") throws {
        lock.lock(); defer { lock.unlock() }
        try enableBiometryLocked(rk: rk, reason: reason)
    }

    /// So por dentro do cofre, sob a trava (`enableBiometry(pin:)`, `disableHardened`). Com a troca da RK em andamento, so a
    /// RK nova entra num slot novo: a de antes (ou o diario que nao se le) recusa, sem mudar nada.
    private func enableBiometryLocked(rk: SecureBytes, reason: String) throws {
        guard securityMode == .normal else { throw Failure.hardenedModeActive }
        // O hash do cadastro de rostos, lido antes de mudar qualquer coisa: sem resposta do servico no prazo, o Face ID nao e
        // ligado sem ele (o slot ficaria sem o `bio.estado`, e a troca de cadastro passaria sem ser vista): tente de novo.
        let (domain, domainSilent) = domainReading(biometryDomainSource)
        if domainSilent { throw Failure.biometryUnavailable }
        if let journal = try readRotationJournalLocked(), !journal.isNew(rk) { throw Failure.storage }
        // E a nova, so com o passo `data` no diario (`rotationHoldsSlotsLocked`).
        guard !rotationHoldsSlotsLocked(rk) else { throw Failure.storage }
        let slot = store.probe(Account.rootByBiometry)
        let lost = store.probe(Account.biometryLost)
        guard slot != .unknown, lost != .unknown else { throw Failure.storage }
        if slot == .present { try biometryLost() }
        let restarted = slot == .present || lost == .present

        // O canario do rosto era da chave de antes: sai com ela (o de agora nasce no fim, com a chave nova).
        try? store.delete(Account.postQuantumCanaryBiometry)
        // O rk.bio de antes guardado tambem era dela: tem de sair, conferido (ele seria usado no lugar do slot novo).
        try? store.delete(Account.biometryBefore)
        guard store.probe(Account.biometryBefore) == .absent else { throw Failure.storage }
        // A chave que o SE nao cria (ou a camada pos-quantica que falta) nao e "cancelado": um erro proprio, e nada mudou.
        do { try wrapper.createKey(.biometry) } catch { throw Self.biometryKeyError(error) }
        // No Android o embrulho ja pede a biometria (a chave AES do rosto): recusado, a chave nova sai e nada muda.
        var blob: Data
        do {
            blob = try wrapper.wrap(rk, slot: .biometry, reason: reason, postQuantum: postQuantumPlan(.biometry))
        } catch {
            wrapper.deleteKey(.biometry)
            throw Self.biometryKeyError(error)
        }
        do {
            try? store.delete(Account.rootByBiometry + Account.pendingSuffix)
            try store.delete(Account.rootByBiometry)
            try store.add(blob, account: Account.rootByBiometry, protection: .standard, context: nil)
            try store.delete(Account.biometryState)
            if let state = domain {
                try store.add(state, account: Account.biometryState, protection: .standard, context: nil)
            }
        } catch {
            dropBiometrySlot()
            throw Failure.storage
        }
        // A conferencia: sem ela o dono descobriria que o atalho nao funciona no dia em que
        // precisasse. Falhou, o slot novo sai, e a marca de perdido (se havia) fica.
        do {
            do {
                let check = try wrapper.unwrap(blob, slot: .biometry, reason: reason)
                defer { check.wipe() }
                guard Hash.constantTimeEqual(check, rk) else { throw Failure.storage }
            } catch let error where !Self.isCancellation(error) && !(error is Failure) && wrapper.fallBackUpgradeKey(.biometry) {
                // Android: a AES do StrongBox nao abriu o que cifrou. Uma vez, a chave no TEE: o embrulho e a conferencia de novo.
                blob = try wrapper.wrap(rk, slot: .biometry, reason: reason, postQuantum: postQuantumPlan(.biometry))
                try store.update(blob, account: Account.rootByBiometry)
                let check = try wrapper.unwrap(blob, slot: .biometry, reason: reason)
                defer { check.wipe() }
                guard Hash.constantTimeEqual(check, rk) else { throw Failure.storage }
            }
        } catch {
            dropBiometrySlot()
            throw Self.biometryKeyError(error)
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
        notePostQuantumCommittedLocked()
        markRotationLocked(.biometry, rk: rk)
        tendPostQuantumCanaryLocked()
    }

    /// O erro de ligar o Face ID: o rosto recusado e "cancelado"; a chave que nao nasce ou nao abre, por um erro que nao e o
    /// rosto, e `biometryKeyFailed` (revisoes do cofre pos-quantico: antes, o SE que nao criava a chave aparecia como cancelado).
    private static func biometryKeyError(_ error: Error) -> Failure {
        if let failure = error as? Failure { return failure }
        if isCancellation(error) { return .cancelled }
        return .biometryKeyFailed
    }

    /// Desliga o Face ID pelo dono: pede o PIN e o rosto (A1), porque com ele desligado o
    /// que pedia os dois passa a pedir so o PIN. Nunca toca o slot do PIN.
    ///
    /// Sob a trava do cofre do comeco ao fim (pentest final, 07/12/2026): a conferencia da calculadora, o PIN, o rosto e a
    /// saida do slot sao uma secao so.
    public func disableBiometry(pin: SecureBytes, reason: String) throws {
        lock.lock(); defer { lock.unlock() }
        // Com o modo calculadora, o rosto depois do PIN e a porta de entrada (decisao do dono 7):
        // desligar o Face ID antes de desligar o modo nao vale. A marca ilegivel tambem recusa.
        guard store.probe(Account.calculatorMode) == .absent else { throw Failure.calculatorModeOn }
        let rk = try unlockWithPINAndBiometryLocked(pin: pin, reason: reason)
        rk.wipe()
        dropBiometrySlot()
    }

    /// Tira o slot do rosto e a chave dele, sem pedir nada: so por dentro do cofre (queda,
    /// ligar que nao conferiu, desligar depois do PIN e do rosto).
    func dropBiometrySlot() {
        try? store.delete(Account.rootByBiometry)
        try? store.delete(Account.rootByBiometry + Account.pendingSuffix)
        try? store.delete(Account.biometryBefore)
        try? store.delete(Account.biometryState)
        // O canario do rosto e embrulhado pela mesma chave: sem ela, nao abre mais, e nao e falha da camada pos-quantica.
        try? store.delete(Account.postQuantumCanaryBiometry)
        wrapper.deleteKey(.biometry)
    }

    /// O cadastro de biometria mudou desde que o Face ID foi ligado aqui? Sem estado
    /// gravado ou sem biometria disponivel agora (bloqueio do sistema), a resposta e
    /// "nao se sabe", tratada como "nao mudou": nada e apagado por duvida.
    public var biometryEnrollmentChanged: Bool {
        guard let saved = try? store.read(Account.biometryState, context: nil), let now = biometryDomainSource() else {
            return false
        }
        return saved != now
    }

    /// Com prazo (`SystemAuthDeadline`): o servico de autenticacao que nao responde vira "nao se sabe" (`nil`), o mesmo de
    /// quando a biometria nao esta disponivel agora, que cada caminho ja trata sem liberar nem apagar nada.
    static func biometryDomainState() -> Data? {
        #if !canImport(LocalAuthentication)
        return KeyPlatform.current.biometryState()
        #else
        return SystemAuthDeadline.shared.read(unknown: Data?.none) { askedBiometryDomainState() }
        #endif
    }

    /// O hash e, no mesmo ato, se o servico respondeu.
    static func answeredBiometryDomainState() -> (state: Data?, answered: Bool) {
        #if !canImport(LocalAuthentication)
        return (KeyPlatform.current.biometryState(), true)
        #else
        let read = SystemAuthDeadline.shared.readAnswered(unknown: Data?.none) { askedBiometryDomainState() }
        return (read.value, read.answered)
        #endif
    }

    #if canImport(LocalAuthentication)
    /// A pergunta em si, sincrona e sem prazo: so por dentro do `SystemAuthDeadline`, nunca na thread que tem a trava do cofre.
    private static func askedBiometryDomainState() -> Data? {
        let context = LAContext()
        defer { context.invalidate() }
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else { return nil }
        if #available(iOS 18.0, macOS 15.0, *) {
            return context.domainState.biometry.stateHash
        }
        return context.evaluatedPolicyDomainState
    }
    #endif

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
        // Sem resposta no prazo: "presente", como em qualquer motivo que nao se sabe. Quem decide e o SEP, na hora do rosto.
        return SystemAuthDeadline.shared.read(unknown: BiometryAvailability.available) {
            let context = LAContext()
            defer { context.invalidate() }
            var error: NSError?
            guard !context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error), let error,
                  error.domain == LAError.errorDomain else { return .available }
            switch LAError.Code(rawValue: error.code) {
            case .biometryNotEnrolled?, .biometryNotAvailable?: return .gone
            default: return .available
            }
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
        try refusePasscodeWithCalculatorLocked(newPIN)
        // Com a guarda parada numa falha definitiva e o slot ja hibrido, o PIN novo nasceria num slot criado nesta mesma versao
        // e o que provou sairia: recusa, sem mudar nada (terceira revisao de 08/12/2026).
        guard !pinRewriteHalted else { throw Failure.postQuantumHeld }
        try replacePINLocked(rk: rk, newPIN: newPIN)
        dropLegacyKeyIfDone()
        notePostQuantumCommittedLocked()
    }

    /// O codigo com letras com o modo calculadora ligado (ou a marca que nao se le): recusa antes de qualquer pedido. A
    /// calculadora so digita numeros; o dono desliga o modo antes, nada e desligado sozinho.
    private func refusePasscodeWithCalculatorLocked(_ newPIN: SecureBytes) throws {
        guard Self.isPasscode(newPIN) else { return }
        guard store.probe(Account.calculatorMode) == .absent else { throw Failure.passcodeNeedsCalculatorOff }
    }

    ///
    /// Com a troca da RK em andamento e os dados ja na nova (o passo `data`), so a RK nova entra num slot do PIN, como em
    /// `enableBiometryLocked`: a de antes (de uma sessao aberta antes de a troca andar) ou o diario que nao se le recusam, sem
    /// mudar nada (revisao de 08/12/2026). Sem o `data`, a de antes ainda e a RK dos dados, e passa.
    ///
    /// Com a guarda do slot de antes em andamento, ela e desfeita antes de qualquer gravacao (`abandonPINHoldLocked`): daqui
    /// nunca sai um slot que abre com o PIN de antes, nem um que embrulha a RK de antes.
    private func replacePINLocked(rk: SecureBytes, newPIN: SecureBytes) throws {
        guard Self.isWellFormed(newPIN) else { throw Failure.malformedPIN }
        if let journal = try readRotationJournalLocked(), journal.steps.contains(.data), !journal.isNew(rk) { throw Failure.storage }
        let pendingAccount = Account.rootByPIN + Account.pendingSuffix
        // As pre-condicoes antes de desfazer a guarda: os dois slots com resposta certa, algum deles gravado, e nenhuma gravacao
        // segurada pela troca da RK. Recusando aqui, a guarda fica como estava.
        let before = [Account.rootByPIN, pendingAccount].map(store.probe)
        guard !before.contains(.unknown), before.contains(.present), !rotationHoldsSlotsLocked(rk) else { throw Failure.storage }
        try abandonPINHoldLocked()
        let main = store.probe(Account.rootByPIN)
        let pending = store.probe(pendingAccount)
        guard main != .unknown, pending != .unknown else { throw Failure.storage }
        if main == .absent, pending == .present {
            // A troca anterior passou do ponto sem volta e a promocao nao terminou (revisao 3, MEDIO-1): o pendente e o slot
            // em vigor, e o principal esta livre. O PIN novo vai para o principal, conferido; o ponto sem volta desta troca e
            // apagar o pendente. Antes disso, qualquer falha deixa o pendente como estava. Antes, isto recusava, e o dono nao
            // trocava mais o PIN nem ligava o Super Security.
            do {
                // O formato pelo plano (`postQuantumPlan`): hibrido so com a criacao provada nesta versao; sem ela, o de antes, e a
                // migracao com a guarda vem depois. Com o chip sem gravar o formato novo neste minuto e o pendente hibrido em
                // vigor, o plano recusa (`unavailable`): nunca o formato de antes por acidente.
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
            markRotationLocked(.pin, rk: rk)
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
        // O unico slot do PIN em vigor (o pendente, ou o principal promovido) embrulha esta RK.
        markRotationLocked(.pin, rk: rk)
        try? promotePendingLocked(rk: rk, pin: newPIN)
    }

    /// Regrava o slot principal com o PIN que abriu o pendente, confere, e so entao
    /// apaga o pendente.
    private func promotePendingLocked(rk: SecureBytes, pin: SecureBytes) throws {
        // Do pendente hibrido, o principal nasce hibrido so com a criacao provada nesta versao (e ai, se o chip nao grava o
        // formato novo neste minuto, a gravacao falha: nunca o formato de antes por acidente). Sem a prova, esta promocao
        // direta, sem guarda (a de ligar o Super Security, a da troca de PIN interrompida), nasce no formato de antes de
        // proposito: o pendente que provou vai sair logo abaixo, e um hibrido novo sem volta nao pode ficar no lugar dele.
        // (Onde a prova entre boots nao vale, o formato do pendente, como sempre.)
        let hybrid: Bool? = slotIsHybrid(suffix: Account.pendingSuffix)
            ? (!wrapper.postQuantumNeedsBootProof || postQuantumCreationProven(.usage)) : nil
        if store.probe(Account.rootByPIN) == .present {
            try store.delete(Account.rootByPIN)
        }
        try writePINSlot(rk: rk, pin: pin, kdf: pinParameters, suffix: "", hybrid: hybrid)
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

    // MARK: Cofre pos-quantico: o formato de cada operacao, o marcador e o teto

    /// `rotation`: nao e migracao de formato, mas usa o mesmo teto: o comeco da troca da RK (`startRotationLocked`) e a passagem
    /// dos dados depois de uma queda (`resolveRootLocked`). `rotationStorage`: a troca da chave dos arquivos do Android
    /// (`advanceStorageRotationLocked`), que um arquivo que o nucleo nao conhece segura para sempre.
    /// `canary` e `canaryBiometry`: o canario entre boots que nao abriu (o dos slots do PIN e o do rosto).
    enum PostQuantumMigration: String, CaseIterable {
        case pin, biometry = "bio", hardened = "and", rotation = "giro", rotationStorage = "giro.arq"
        case canary = "canario", canaryBiometry = "canario.bio"

        /// O INTERRUPTOR da migracao pos-quantica no iPhone (a unica constante; `postQuantumMigrates` e o unico ponto que a le).
        /// Falso: o cofre fica exatamente no formato de antes. Nenhum canario e plantado nem conferido, nenhuma guarda comeca,
        /// nenhuma chave ML-KEM e criada (nem a do teste do chip, `upgradesWraps`, nem a da sonda, `postQuantumRespondsLocked`:
        /// nenhuma das duas e consultada), e toda regravacao sai no formato de antes. O que ja e hibrido continua ABRINDO
        /// normalmente (abrir nunca passa por aqui). Uma guarda que ja estava de pe termina sem criar nada: o novo que abre
        /// num boot posterior fica; o novo que nao abre, com o de antes aberto, sai na hora (sem sonda e sem esperar a segunda
        /// falha).
        /// Nao desliga: a leitura dos formatos novos, o Android (onde o PIN nao muda de formato e a chave nova do rosto e uma
        /// chave comum do Keystore), a troca da RK, nem as recusas do prazo do servico de autenticacao.
        static let enabled = true
    }

    /// O interruptor deste cofre: o do modulo, sempre; so os testes trocam.
    var postQuantumMigrationEnabled = PostQuantumMigration.enabled

    /// O unico ponto que le o interruptor. Onde a prova entre boots nao vale (o Android), nada muda.
    private var postQuantumMigrates: Bool { !wrapper.postQuantumNeedsBootProof || postQuantumMigrationEnabled }

    /// A versao do sistema em numeros (maior.menor.correcao e a compilacao do sistema), para a marca da criacao provada: o
    /// texto de `operatingSystemVersionString` muda com o idioma do aparelho, e trocar o idioma nao e outra versao.
    static func numericSystemVersion() -> String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        var text = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        #if canImport(Darwin)
        var size = 0
        if sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 1 {
            var buffer = [CChar](repeating: 0, count: size)
            if sysctlbyname("kern.osversion", &buffer, &size, nil, 0) == 0 {
                text += " " + String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
        }
        #endif
        return text
    }

    /// A de producao. Nos testes (o cofre com o custo fixo do PIN), a mesma `systemVersion` que o teste troca.
    private var creationStamp: Data { Data(stampVersion.utf8) }

    /// A versao do sistema de todas as marcas (o canario, a prova, a criacao, o teto): em numeros. As marcas gravadas antes
    /// com o texto de `operatingSystemVersionString` nao batem com ela e valem como "de outra versao" (o lado seguro: nao
    /// provam nada, e o teto recomeca). `numericVersionOverride`: so os testes.
    private var stampVersion: String { numericVersionOverride ?? (fixedPINParameters.map { _ in systemVersion } ?? Self.numericSystemVersion()) }
    var numericVersionOverride: String?

    /// Quantas falhas de uma migracao, na mesma versao do sistema, param de tentar.
    static let postQuantumFailureCap: UInt8 = 3

    /// A versao do sistema que zera o teto quando muda (uma atualizacao do iOS pode ter consertado a causa). Os testes trocam.
    var systemVersion: String = ProcessInfo.processInfo.operatingSystemVersionString

    /// O build do app, gravado no teto ao lado da versao do sistema: um build novo tambem zera a contagem (a causa pode ter
    /// sido do app). Quem monta o cofre poe, uma vez, antes do primeiro uso; vazio, so a versao do sistema, como antes.
    /// No Android ele pode chegar depois do primeiro uso (o sistema que so respondeu a identidade do pacote numa segunda
    /// leitura, `Pacote.aviso`), de outra thread: por isso a trava propria.
    public var appBuild: String {
        get { appBuildLock.lock(); defer { appBuildLock.unlock() }; return storedAppBuild }
        set { appBuildLock.lock(); storedAppBuild = newValue; appBuildLock.unlock() }
    }
    private let appBuildLock = NSLock()
    private var storedAppBuild = ""

    /// O que o registro do teto guarda depois da contagem: a versao do sistema e, quando ha, o build do app.
    private var failureStamp: Data { Data((appBuild.isEmpty ? stampVersion : stampVersion + "\u{0}" + appBuild).utf8) }

    /// O formato dos embrulhos de `slot` nesta operacao, decidido uma vez e passado ao embrulho: o do aparelho, ou, com o
    /// `pq.exigido` (ou o chaveiro que nao sabe dizer), sem a ML-KEM agora, `unavailable`: nunca regrava no formato de antes.
    ///
    /// No aparelho que grava o formato novo e exige o canario (`postQuantumNeedsBootProof`, o iPhone): so com a marca dele, ou
    /// onde esse tipo de slot ja e hibrido (`postQuantumAllowed`). Sem isso, o formato de antes, que funciona: nunca e uma
    /// volta, porque nada desse tipo foi hibrido ainda. O chaveiro que nao sabe dizer: `unavailable`.
    ///
    /// Os slots do PIN (`kpin`, `kpin.novo`) onde o canario vale (revisao de 08/12/2026): o formato novo so quando esse tipo
    /// de slot JA e hibrido neste aparelho (`postQuantumEstablished`). A marca do canario sozinha nao basta aqui: ela so
    /// autoriza a migracao com a guarda do slot de antes (`startMigrationHoldLocked`), que e o unico caminho que leva o slot
    /// do PIN ao formato novo pela primeira vez. Assim a troca de PIN, a troca da RK e desligar o Super Security nunca criam o
    /// primeiro hibrido apagando, no mesmo passo, o slot que funcionava: gravam no formato em vigor, e a migracao vem depois.
    func postQuantumPlan(_ slot: WrapSlot) throws -> Bool {
        // O interruptor desligado: o formato de antes, sem consultar o chip.
        guard postQuantumMigrates else { return false }
        if wrapper.upgradesWraps(slot) {
            // Onde o canario vale, todo slot (o PIN, o miolo do Super Security, o rosto) so sai no formato novo quando esse tipo
            // JA e hibrido aqui. A primeira vez de cada um e so pelo caminho que guarda o de antes: a guarda do slot do PIN, e a
            // do rk.bio (`BiometryBefore`) e a do rk.and (`HardenedBefore`).
            // E mais (quarta revisao): so com a CRIACAO provada nesta versao do sistema (`postQuantumCreationProven`). Regravar
            // um registro hibrido cria uma chave ML-KEM nova e apaga a que abria; numa versao que criasse mal, o registro novo
            // nao reabriria depois de reiniciar, e nao ha registro de antes para guardar quando o PIN muda (ele abriria com o
            // PIN antigo). Sem a prova, a regravacao sai no formato de antes, que nao depende de chave nova nenhuma, e a
            // migracao com a guarda leva o registro de volta ao formato novo nos reinicios seguintes.
            if wrapper.postQuantumNeedsBootProof {
                let kind = Self.postQuantumClass(slot)
                return try postQuantumEstablished(kind) && postQuantumCreationProven(kind)
            }
            return try postQuantumAllowed(Self.postQuantumClass(slot))
        }
        guard HybridWrap.slots.contains(slot) else { return false }
        // O chip nao grava o formato novo agora. Com um registro desse tipo ja hibrido em vigor (ou o `pq.exigido`, ou sem
        // resposta), recusa: nunca o formato de antes por cima de um hibrido.
        if wrapper.postQuantumNeedsBootProof, try hybridInForce(Self.postQuantumClass(slot)) { throw EnclaveError.unavailable }
        switch store.probe(Account.postQuantumRequired) {
        case .absent: return false
        case .present, .unknown: throw EnclaveError.unavailable
        }
    }

    /// Grava o `pq.exigido` quando um registro em vigor ja e hibrido: o primeiro commit no formato novo. So acrescenta.
    /// Onde o canario vale, anota tambem, por tipo de slot, que ele ja foi hibrido (`PostQuantumProof.committed`).
    func notePostQuantumCommittedLocked() {
        if wrapper.postQuantumNeedsBootProof {
            for kind in PostQuantumClass.allCases where (try? hybridInForce(kind)) == true { notePostQuantumClassCommittedLocked(kind) }
        }
        guard store.probe(Account.postQuantumRequired) == .absent, committedPostQuantum else { return }
        try? store.add(Data([1]), account: Account.postQuantumRequired, protection: .standard, context: nil)
    }

    // MARK: Cofre pos-quantico: a guarda do slot de antes (revisao de 08/12/2026; docs/cofre-pos-quantico.md §5.8)
    //
    // O problema: o canario aberto depois de reiniciar prova que o chip REABRE uma chave ML-KEM guardada. O que nasceu numa
    // versao do sistema e abriu na seguinte nao prova que a versao nova CRIA direito. A migracao do slot do PIN criava a chave
    // no mesmo destravar, conferia so no mesmo processo e apagava o slot de antes: com um defeito so na criacao, o PIN certo
    // deixava de abrir no reinicio seguinte, e so sobravam as palavras.
    //
    // A regra: num aparelho que exige a prova entre boots (`postQuantumNeedsBootProof`), nenhum slot do PIN sai por causa da
    // migracao antes de o slot que o substitui abrir num boot posterior ao que o gravou, com certeza (o mesmo criterio do
    // canario: identidade de boot diferente E tempo desde o boot menor). O proprio slot novo e a prova, entao nao depende de
    // versao do sistema. Ate la ficam os dois, com o MESMO PIN e a mesma RK, e a guarda (`pq.pin.guarda`) diz qual e o novo.
    //
    // Nenhum mecanismo novo no chip nem no chaveiro: os dois slots sao o principal e o pendente de sempre (`rk.pin` com a
    // `kpin`, `rk.pin.novo` com a `kpin.novo`), os mesmos da troca de PIN. Como a chave de cada posicao e fixa, o slot novo
    // nasce no pendente e so chega ao principal regravado. Por isso sao duas voltas, cada uma com a mesma regra:
    //   1. o hibrido nasce no pendente, o de antes fica no principal. O pendente abriu num boot posterior: o de antes sai;
    //   2. o principal novo nasce ao lado do pendente (que ja provou). O principal abriu num boot posterior: o pendente sai.
    // O novo que nao abre com o PIN que o de antes aceitou sai, o cofre fica no que abre, e a falha e definitiva nesta versao
    // do sistema e neste build (a contagem 255).
    //
    // A tentativa de PIN e uma so: ela e contada antes, e os dois slots sao conferidos dentro dela, com o mesmo PIN, cada um
    // pela sua chave do chip. O de antes nao tem contador proprio nem aceita outro PIN.
    // Trocar o PIN, a troca da RK e ligar o Super Security desfazem a guarda antes de gravar (`abandonPINHoldLocked`, o
    // `settles` do destravar): o novo sem prova sai, e o que sobra passa pelo caminho de sempre, que nao deixa slot com o PIN
    // de antes nem com a RK de antes. Apagar tudo leva os dois slots (`rootAccounts`) e a guarda.

    /// A guarda gravada. Versao (1) | qual slot e o novo (1) | boot (16) | tempo desde o boot (8).
    ///
    /// O boot e o tempo dizem "o slot novo ja existia naquele instante daquele boot". A cada destravar que nao prova nada, os
    /// dois passam a ser os de agora (o slot e o mesmo): a afirmacao continua verdadeira.
    struct PINHold: Equatable {
        /// Qual posicao guarda o slot novo. A outra guarda o de antes.
        enum Candidate: UInt8 {
            /// A primeira volta: o hibrido no pendente, o de antes no principal.
            case pending = 0
            /// A segunda volta: o principal novo, ao lado do pendente que ja provou.
            case main = 1

            var suffix: String { self == .main ? "" : Account.pendingSuffix }
            var fallbackSuffix: String { self == .main ? Account.pendingSuffix : "" }
        }

        static let version: UInt8 = 1
        /// O formato 2: o mesmo registro, com a anotacao de que o slot novo ja falhou uma vez com o PIN certo (`faltered`).
        static let falteredVersion: UInt8 = 2
        static let length = 1 + 1 + 16 + 8
        var candidate: Candidate
        var boot: [UInt8]
        var uptime: TimeInterval
        /// O slot novo nao abriu uma vez, com o PIN que o de antes aceitou e o chip respondendo. Pode ter sido passageiro:
        /// nada saiu. So a segunda falha, em outro destravar, e a definitiva. Sai quando o novo volta a abrir.
        var faltered = false
        /// A versao do sistema em que o slot novo nasceu, depois dos 26 bytes de sempre (vazia: nao se sabe). Se ele reabrir
        /// num boot posterior ainda nela, a criacao esta provada nessa versao (`pq.criacao`).
        var born = Data()

        init(candidate: Candidate, now: (boot: [UInt8], uptime: TimeInterval), born: Data = Data()) {
            self.born = born
            self.candidate = candidate
            // Sem identidade de boot, ou com o tempo invalido: o boot desconhecido, que nunca prova (so o proximo carimbo).
            let valid = now.boot.count == 16 && now.uptime.isFinite && now.uptime >= 0
            boot = valid ? now.boot : PINPolicy.unknownBoot
            uptime = valid ? now.uptime : 0
        }

        init?(_ data: Data) {
            let bytes = [UInt8](data)
            guard bytes.count >= Self.length, bytes.count <= Self.length + 255, bytes[0] == Self.version || bytes[0] == Self.falteredVersion,
                  let candidate = Candidate(rawValue: bytes[1]) else { return nil }
            born = Data(bytes[Self.length...])
            self.candidate = candidate
            faltered = bytes[0] == Self.falteredVersion
            boot = Array(bytes[2..<18])
            uptime = TimeInterval(bitPattern: bytes[18..<26].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
            guard uptime.isFinite, uptime >= 0 else { return nil }
        }

        var encoded: Data {
            var out = Data([faltered ? Self.falteredVersion : Self.version, candidate.rawValue])
            out.append(contentsOf: boot)
            out.append(contentsOf: uptime.bitPattern.bigEndianByteArray)
            out.append(born.prefix(255))
            return out
        }

        /// O criterio do canario (`PostQuantumCanary.isFromEarlierBoot`): outro boot, com certeza.
        func isFromEarlierBoot(than now: (boot: [UInt8], uptime: TimeInterval)) -> Bool {
            RootKeyVault.isEarlierBoot(boot: boot, uptime: uptime, than: now)
        }
    }

    /// Agora e outro boot, com certeza, em relacao ao instante gravado. Boot desconhecido: nao.
    ///
    /// - Com a identidade de sessao de boot do sistema nas duas pontas (o Mac e o simulador), outra identidade basta: ela so
    ///   muda reiniciando.
    /// - Com a identidade tirada do INSTANTE do boot (o iPhone: a sandbox recusa a de sessao, e o que se le e o
    ///   `kern.boottime`, marcado com `PINPolicy.boottimeMark`), a identidade muda tambem quando alguem acerta a hora a mao,
    ///   sem reiniciar nada. Por isso, de proposito, ela so vale junto com o tempo desde o boot MENOR que o gravado, que so
    ///   volta atras reiniciando. O custo: o reinicio em que o app e aberto mais tarde (em tempo desde o boot) que o ultimo
    ///   carimbo nao prova; o carimbo passa a ser o de agora, cada destravar seguinte do mesmo boot o leva adiante, e o
    ///   reinicio seguinte prova (o primeiro destravar depois de reiniciar vem antes do ultimo do boot anterior).
    static func isEarlierBoot(boot: [UInt8], uptime: TimeInterval, than now: (boot: [UInt8], uptime: TimeInterval)) -> Bool {
        guard boot.count == 16, now.boot.count == 16, boot != PINPolicy.unknownBoot, now.boot != PINPolicy.unknownBoot,
              !PINPolicy.isSameBoot(boot, now.boot) else { return false }
        let derived = Array(boot.prefix(8)) == PINPolicy.boottimeMark || Array(now.boot.prefix(8)) == PINPolicy.boottimeMark
        return derived ? now.uptime < uptime : true
    }

    /// A guarda lida. `unknown`: o chaveiro nao soube dizer, e nenhum slot sai nem e regravado.
    enum PINHoldState {
        case none
        case unknown
        case held(PINHold)
    }

    /// A guarda lida e com formato invalido e refeita com o instante de agora (so um reinicio depois daqui prova): o novo e
    /// o principal se ele ja e hibrido (a segunda volta), senao o pendente. Qualquer das duas respostas e segura: um slot so
    /// sai com o outro aberto neste destravar, e o de antes so depois de o novo abrir num boot posterior ao carimbo.
    private func readPINHoldLocked() -> PINHoldState {
        switch store.probe(Account.pinHold) {
        case .absent: return .none
        case .unknown: return .unknown
        case .present:
            guard let data = try? store.read(Account.pinHold, context: nil) else { return .unknown }
            if let hold = PINHold(data) { return .held(hold) }
            let mainIsNew = store.probe(Account.rootByPIN) == .present && slotIsHybrid(suffix: "")
            let repaired = PINHold(candidate: mainIsNew ? .main : .pending, now: bootClock())
            guard (try? store.update(repaired.encoded, account: Account.pinHold)) != nil,
                  (try? store.read(Account.pinHold, context: nil)) == repaired.encoded else { return .unknown }
            return .held(repaired)
        }
    }

    /// Ha uma guarda gravada (ou o chaveiro nao sabe dizer). Para os testes e para quem recusa antes de pedir o PIN. So le.
    var pinHoldInPlace: Bool { store.probe(Account.pinHold) != .absent }

    /// A guarda de agora, para os testes. So le.
    var pinHold: PINHold? {
        guard let data = try? store.read(Account.pinHold, context: nil) else { return nil }
        return PINHold(data)
    }

    /// A guarda sai, conferida.
    private func dropPINHoldLocked() -> Bool {
        try? store.delete(Account.pinHold)
        return store.probe(Account.pinHold) == .absent
    }

    /// Um slot do PIN sai, conferido: primeiro o embrulho da RK; so com ele fora, o registro, o tamanho e (no pendente) a chave.
    /// A chave do principal fica: a gravacao do principal seguinte a substitui (`createPINKey`). Falso: o embrulho nao saiu, e
    /// nada mais foi tocado.
    private func dropPINSlotLocked(suffix: String) -> Bool {
        try? store.delete(Account.rootByPIN + suffix)
        guard store.probe(Account.rootByPIN + suffix) == .absent else { return false }
        try? store.delete(Account.pinKDF + suffix)
        try? store.delete(Account.pinLength + suffix)
        if !suffix.isEmpty { wrapper.deleteKey(.pinPending) }
        return true
    }

    /// O slot novo abriu e nada se provou: a guarda ganha o instante de agora, e a anotacao de falha (se havia) sai.
    private func restampPINHoldLocked(_ hold: PINHold) {
        var now = PINHold(candidate: hold.candidate, now: bootClock(), born: hold.born)
        if now.boot == PINPolicy.unknownBoot {
            guard hold.faltered else { return }
            now = hold
            now.faltered = false
        }
        try? store.update(now.encoded, account: Account.pinHold)
    }

    /// A primeira falha do slot novo com o PIN certo: so a anotacao na guarda, com o mesmo instante.
    private func notePINHoldFalteredLocked(_ hold: PINHold) {
        var noted = hold
        noted.faltered = true
        try? store.update(noted.encoded, account: Account.pinHold)
    }

    /// A troca da RK vai regravar o slot do PIN neste destravar ou no proximo (o passo `pin` por fazer, ou a troca pedida e
    /// ainda sem comecar): a guarda nao comeca agora, para nao ser desfeita logo em seguida.
    private func rotationBlocksPINHoldLocked(_ rk: SecureBytes) -> Bool {
        rotationPendingLocked(.pin, rk: rk) || store.probe(Account.rotationRequest) != .absent
    }

    /// A guarda parou numa falha definitiva (ou no teto) e o slot do PIN ja e hibrido aqui: qualquer regravacao dele criaria
    /// outro hibrido nesta mesma versao do sistema e deste build, apagando o que ja provou. A troca da RK nao regrava o slot
    /// (o passo `pin` espera), e trocar o PIN e ligar o Super Security recusam (`Failure.postQuantumHeld`). O chaveiro que
    /// nao sabe dizer: tambem (na duvida, nada e regravado).
    ///
    /// So quando a regravacao sairia HIBRIDA (quinta revisao de 08/12/2026). Com a falha definitiva anotada, a criacao esta
    /// desmentida e o plano manda o formato de antes, que e seguro: ai nada e recusado, e quem precisa trocar um PIN visto nao
    /// fica preso ate um build novo. Sobra recusar quando nao se sabe o formato (o chaveiro sem resposta).
    private var pinRewriteHalted: Bool {
        guard wrapper.postQuantumNeedsBootProof, pinHoldStopped, (try? postQuantumEstablished(.usage)) != false else { return false }
        return (try? postQuantumPlan(.pin)) != false
    }

    /// Para a tela (so le, sem a trava): trocar o PIN e ligar o Super Security estao recusados por `postQuantumHeld`.
    public var postQuantumHeldBack: Bool { securityMode == .normal && pinRewriteHalted }

    /// A promocao do pendente passa pela guarda: o aparelho exige a prova entre boots e o pendente e hibrido. Onde nao (o
    /// Android, o formato de antes), a promocao de sempre.
    private func guardsPINPromotionLocked() -> Bool {
        wrapper.postQuantumNeedsBootProof && slotIsHybrid(suffix: Account.pendingSuffix)
    }

    /// A guarda nao comeca de novo: a migracao do slot do PIN no teto (ou na falha definitiva, a contagem 255) nesta versao do
    /// sistema e neste build, ou o canario dos slots do PIN na falha que nao recomeca.
    private var pinHoldStopped: Bool { postQuantumCapped(.pin) || stickyCanaryFailure(.usage) }

    /// O slot novo nao abriu com o PIN que o de antes aceitou: a falha definitiva.
    /// - `pq.falhas.pin` com a contagem 255, na versao do sistema e no build de agora: a migracao do slot nao tenta de novo
    ///   neles (`postQuantumCapped`);
    /// - a falha que nao recomeca do canario dos slots do PIN (`noteStickyCanaryFailureLocked`): nenhum canario novo prova
    ///   neste build;
    /// - a marca do canario sai, quando esse tipo de slot ainda nao e hibrido aqui: sem ela, nada desse tipo (o miolo do Super
    ///   Security tambem) vai para o formato novo pela primeira vez neste build. Com um registro hibrido ja em vigor, ela
    ///   fica: nada regride.
    private func notePINHoldFailureLocked() {
        let record = Data([UInt8.max]) + failureStamp
        let account = Account.postQuantumFailures + PostQuantumMigration.pin.rawValue
        if (try? store.update(record, account: account)) == nil {
            try? store.add(record, account: account, protection: .standard, context: nil)
        }
        noteStickyCanaryFailureLocked(.usage)
        // Um canario plantado nesta versao nao tem mais o que provar neste build.
        try? store.delete(PostQuantumClass.usage.canaryAccount)
        if (try? postQuantumEstablished(.usage)) == false { try? store.delete(PostQuantumClass.usage.proofAccount) }
        // A criacao nesta versao esta desmentida.
        revokePostQuantumCreationLocked(.usage)
    }

    /// As falhas passageiras: contagem (1) | boot da ultima (16) | versao do sistema e build (`failureStamp`). Uma por boot.
    private func transientRecord() -> (count: UInt8, boot: [UInt8]) {
        guard let data = try? store.read(Account.postQuantumTransient, context: nil), data.count >= 17,
              Data(data.dropFirst(17)) == failureStamp else { return (0, PINPolicy.unknownBoot) }
        return (data[data.startIndex], Array(data.dropFirst().prefix(16)))
    }

    /// O chip nao respondeu neste destravar (a sonda falhou). Conta uma vez por boot conhecido; nunca vai para o teto nem mexe
    /// em slot. Com tres boots na mesma versao do sistema e no mesmo build, a linha de Seguranca aparece (`postQuantumStalled`):
    /// sem isso, um chip que nunca responde deixava a protecao parada para sempre, sem aviso.
    private func notePostQuantumTransientLocked() {
        let now = bootClock()
        guard now.boot.count == 16, now.boot != PINPolicy.unknownBoot else { return }
        let last = transientRecord()
        guard last.count == 0 || !PINPolicy.isSameBoot(last.boot, now.boot) else { return }
        let record = Data([last.count == UInt8.max ? last.count : last.count + 1]) + Data(now.boot) + failureStamp
        if (try? store.update(record, account: Account.postQuantumTransient)) == nil {
            try? store.add(record, account: Account.postQuantumTransient, protection: .standard, context: nil)
        }
    }

    /// O chip voltou a responder e a protecao andou (o canario provou, a guarda confirmou): a contagem sai.
    private func clearPostQuantumTransientLocked() {
        if store.probe(Account.postQuantumTransient) != .absent { try? store.delete(Account.postQuantumTransient) }
    }

    /// Tres boots com o chip sem responder, nesta versao do sistema e neste build. So le.
    private var postQuantumTransientStalled: Bool { transientRecord().count >= Self.postQuantumFailureCap }

    /// O chip cria e abre agora uma chave de teste da camada pos-quantica (a mesma do canario dos slots do PIN). Separa "o
    /// embrulho guardado nao reabre" de "o chip nao responde agora" (o aparelho que travou no meio, uma falha passageira), que
    /// devolvem o mesmo erro.
    private func postQuantumRespondsLocked() -> Bool {
        guard let probe = try? SecureBytes.random(count: 32) else { return false }
        defer { probe.wipe() }
        guard let blob = try? wrapper.sealPostQuantumCanary(probe), let back = try? wrapper.openPostQuantumCanary(blob) else { return false }
        defer { back.wipe() }
        return Hash.constantTimeEqual(back, probe)
    }

    /// A primeira volta: o slot hibrido nasce no pendente, conferido, e a guarda e gravada. O principal (o de antes) nao e
    /// tocado. Qualquer falha desfaz o pendente e conta no teto da migracao.
    ///
    /// Quedas: antes da guarda gravada ficam os dois slots sem guarda, que o destravar seguinte trata como uma troca de PIN
    /// interrompida (o principal abre primeiro e o pendente sai): volta ao comeco, com o de antes intacto.
    private func startMigrationHoldLocked(rk: SecureBytes, pin: SecureBytes) {
        guard store.probe(Account.rootByPIN) == .present, store.probe(Account.rootByPIN + Account.pendingSuffix) == .absent,
              store.probe(Account.pinHold) == .absent else { return }
        do {
            try writePINSlot(rk: rk, pin: pin, kdf: pinParameters, suffix: Account.pendingSuffix, hybrid: true)
            try confirm(pin: pin, suffix: Account.pendingSuffix, matches: rk)
            let hold = PINHold(candidate: .pending, now: bootClock(), born: creationStamp)
            try store.add(hold.encoded, account: Account.pinHold, protection: .standard, context: nil)
            guard (try? store.read(Account.pinHold, context: nil)) == hold.encoded else { throw Failure.storage }
        } catch {
            // O pendente sai antes da guarda: nunca fica uma guarda apontando para um slot que nao e o novo.
            deleteSlot(suffix: Account.pendingSuffix)
            _ = dropPINHoldLocked()
            countPostQuantumFailure(.pin)
        }
    }

    /// A segunda volta: so existe o pendente (hibrido, o que acabou de abrir). A guarda e gravada primeiro, dizendo que o novo
    /// e o principal; depois o principal nasce, conferido. O pendente nao e tocado. Qualquer falha desfaz o principal e a
    /// guarda, e conta no teto.
    ///
    /// Quedas: com a guarda gravada e sem o principal, o destravar seguinte tira a guarda e comeca de novo; com o principal
    /// gravado e nao conferido, ele e conferido do jeito mais forte, abrindo num boot posterior.
    private func startPromotionHoldLocked(rk: SecureBytes, pin: SecureBytes) {
        guard postQuantumMigrates, store.probe(Account.rootByPIN) == .absent, store.probe(Account.rootByPIN + Account.pendingSuffix) == .present,
              store.probe(Account.pinHold) == .absent else { return }
        let hold = PINHold(candidate: .main, now: bootClock(), born: creationStamp)
        do {
            try store.add(hold.encoded, account: Account.pinHold, protection: .standard, context: nil)
            guard (try? store.read(Account.pinHold, context: nil)) == hold.encoded else { throw Failure.storage }
            // Sempre hibrido, dito aqui (o pendente e hibrido): se o chip nao grava o formato novo neste minuto, a gravacao falha,
            // em vez de o principal "novo" nascer no formato de antes e depois tomar o lugar do hibrido que provou.
            try writePINSlot(rk: rk, pin: pin, kdf: pinParameters, suffix: "", hybrid: true)
            try confirm(pin: pin, suffix: "", matches: rk)
        } catch {
            _ = dropPINSlotLocked(suffix: "")
            // Com o principal que nao saiu, a guarda fica: o destravar seguinte confere os dois, e o que nao abrir sai.
            if store.probe(Account.rootByPIN) == .absent { _ = dropPINHoldLocked() }
            countPostQuantumFailure(.pin)
        }
    }

    /// Antes de trocar o PIN (e de a troca da RK regravar o slot): a guarda em andamento e desfeita. O slot novo, ainda sem
    /// prova, sai; fica o de antes, e a troca segue pelo caminho de sempre, que apaga o slot que sobrou com o PIN de antes (ou
    /// com a RK de antes). O novo sai primeiro e a guarda depois: a queda entre os dois deixa a guarda com um slot so, que o
    /// destravar seguinte tira. Sem resposta do chaveiro, ou com um dos dois que nao sai: erro, e nada mais muda.
    private func abandonPINHoldLocked() throws {
        switch readPINHoldLocked() {
        case .none:
            return
        case .unknown:
            throw Failure.storage
        case .held(let guarded):
            let slots = [Account.rootByPIN, Account.rootByPIN + Account.pendingSuffix].map(store.probe)
            guard !slots.contains(.unknown) else { throw Failure.storage }
            if slots[0] == .present, slots[1] == .present {
                guard dropPINSlotLocked(suffix: guarded.candidate.suffix) else { throw Failure.storage }
            }
            guard dropPINHoldLocked() else { throw Failure.storage }
        }
    }

    // MARK: Cofre pos-quantico: a guarda do rk.bio de antes (terceira revisao de 08/12/2026; docs/cofre-pos-quantico.md §5.9)
    //
    // O rk.bio hibrido nasce com uma chave ML-KEM criada na hora e tomava o lugar do de antes no mesmo passo. Se ele nao
    // reabrisse depois de reiniciar, o PIN continuava abrindo, mas o Face ID nao, e com o modo calculadora (PIN e rosto) o app
    // nao abria ate o dono trocar o cadastro de rostos e esperar 24 horas.
    //
    // A regra, a mesma do slot do PIN: o rk.bio de antes fica guardado (`rk.bio.antes`) ate o hibrido abrir num boot posterior
    // ao da migracao, com certeza. A `kbio` e a mesma para os dois formatos: nada muda no chip. Enquanto o de antes existe, o
    // Face ID abre POR ELE (o que sempre abriu), e o hibrido e conferido na mesma sessao, sem pedido a mais (a vigia). O hibrido
    // que nao abre na sessao: o de antes volta a ser o rk.bio, e a falha conta no teto da migracao do rosto.
    // Com o de antes guardado, o rk.bio nao conta como hibrido em vigor (`hybridInForce`), a troca da RK espera para regravar
    // o rosto, e a migracao nao comeca com a troca da RK em andamento: nenhum dos dois embrulha uma RK que o diario nao leve.

    /// O rk.bio de antes. Versao 2: versao (1) | boot (16) | tempo desde o boot (8) | tamanho da versao do sistema (1) | a
    /// versao do sistema em que o hibrido nasceu | o embrulho de antes.
    /// Versao 1 (a da terceira revisao, sem a versao do sistema): versao (1) | boot (16) | tempo (8) | o embrulho de antes. So
    /// e lida, com `born` vazio (a criacao nunca e provada por ela); nunca mais gravada.
    struct BiometryBefore: Equatable {
        static let version: UInt8 = 2
        static let legacyVersion: UInt8 = 1
        var boot: [UInt8]
        var uptime: TimeInterval
        var born: Data
        let blob: Data

        init(blob: Data, now: (boot: [UInt8], uptime: TimeInterval), born: Data = Data()) {
            let valid = now.boot.count == 16 && now.uptime.isFinite && now.uptime >= 0
            boot = valid ? now.boot : PINPolicy.unknownBoot
            uptime = valid ? now.uptime : 0
            self.born = Data(born.prefix(255))
            self.blob = blob
        }

        init?(_ data: Data) {
            let bytes = [UInt8](data)
            guard bytes.count > 25 else { return nil }
            switch bytes[0] {
            case Self.legacyVersion where bytes[25] == 0x04:
                // O layout da terceira revisao: o embrulho de antes (o ECIES, que comeca pelo ponto da curva, 0x04) logo aqui.
                born = Data()
                blob = Data(bytes[25...])
            case Self.legacyVersion:
                // Versao 1 sem o 0x04 nessa posicao: um registro da quarta revisao, que ja tinha a versao do sistema antes do
                // embrulho e ainda gravava a versao 1. Lido como o layout de agora.
                let size = Int(bytes[25])
                guard bytes.count > 26 + size else { return nil }
                born = Data(bytes[26..<26 + size])
                blob = Data(bytes[(26 + size)...])
            case Self.version:
                let size = Int(bytes[25])
                guard bytes.count > 26 + size else { return nil }
                born = Data(bytes[26..<26 + size])
                blob = Data(bytes[(26 + size)...])
            default:
                return nil
            }
            boot = Array(bytes[1..<17])
            uptime = TimeInterval(bitPattern: bytes[17..<25].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
            guard uptime.isFinite, uptime >= 0 else { return nil }
        }

        var encoded: Data {
            var out = Data([Self.version])
            out.append(contentsOf: boot)
            out.append(contentsOf: uptime.bitPattern.bigEndianByteArray)
            out.append(UInt8(born.count))
            out.append(born)
            out.append(blob)
            return out
        }

        func isFromEarlierBoot(than now: (boot: [UInt8], uptime: TimeInterval)) -> Bool {
            RootKeyVault.isEarlierBoot(boot: boot, uptime: uptime, than: now)
        }
    }

    /// O rk.bio de antes guardado, para os testes. So le.
    var biometryBefore: BiometryBefore? {
        guard let data = try? store.read(Account.biometryBefore, context: nil) else { return nil }
        return BiometryBefore(data)
    }

    /// O de antes que este rosto deve usar: so com o rk.bio de agora hibrido e o registro legivel. O que sobrou sem servir (o
    /// rk.bio ja voltou ao formato de antes numa queda, o registro estragado) sai. Sem resposta do chaveiro: nil, e nada sai.
    private func usableBiometryBeforeLocked(current: Data) -> BiometryBefore? {
        guard store.probe(Account.biometryBefore) == .present, let data = try? store.read(Account.biometryBefore, context: nil) else { return nil }
        if HybridWrap.isHybrid(current), let before = BiometryBefore(data), !HybridWrap.isHybrid(before.blob) { return before }
        try? store.delete(Account.biometryBefore)
        return nil
    }

    /// Antes de o rk.bio hibrido tomar o lugar do de antes: o de antes vai para o `rk.bio.antes`, gravado e lido de volta. So
    /// onde a prova entre boots vale. Com a troca da RK em andamento, recusa (a migracao espera a troca terminar).
    ///
    /// `born`: a versao do sistema em que o hibrido que vai tomar o lugar nasceu (a de agora, na migracao feita na hora; a
    /// gravada ao lado do preparo, quando ele foi preparado depois de um PIN).
    private func keepBiometryBeforeLocked(_ current: Data, born: Data) throws {
        guard wrapper.postQuantumNeedsBootProof, !HybridWrap.isHybrid(current) else { return }
        guard store.probe(Account.rotationJournal) == .absent else { throw Failure.storage }
        try? store.delete(Account.biometryBefore)
        guard store.probe(Account.biometryBefore) == .absent else { throw Failure.storage }
        let record = BiometryBefore(blob: current, now: bootClock(), born: born).encoded
        try store.add(record, account: Account.biometryBefore, protection: .standard, context: nil)
        guard (try? store.read(Account.biometryBefore, context: nil)) == record else { throw Failure.storage }
    }

    /// A migracao do rk.bio para o formato novo nao comeca agora: a troca da RK esta em andamento num aparelho que guarda o de
    /// antes (o de antes embrulharia a RK de antes, e o novo, a nova).
    private var biometryGuardWaitsRotationLocked: Bool {
        wrapper.postQuantumNeedsBootProof && store.probe(Account.rotationJournal) != .absent
    }

    /// O desfecho do rosto que abriu pelo rk.bio de antes, com o hibrido conferido na mesma sessao.
    /// - O hibrido abriu a mesma RK, num boot posterior ao da migracao, com certeza: o de antes sai. Dali em diante o rk.bio
    ///   conta como hibrido em vigor.
    /// - Abriu, no mesmo boot (ou sem como saber): o de antes ganha o instante de agora.
    /// - Nao abriu: o de antes volta a ser o rk.bio (o `update`, conferido), o guardado sai, e a falha conta no teto.
    private func settleBiometryBeforeLocked(_ before: BiometryBefore, hybridOpened: Bool) {
        guard hybridOpened else {
            // A criacao do rosto nesta versao esta desmentida, antes de qualquer outra gravacao.
            revokePostQuantumCreationLocked(.biometry)
            try? store.update(before.blob, account: Account.rootByBiometry)
            guard (try? store.read(Account.rootByBiometry, context: nil)) == before.blob else { return }
            try? store.delete(Account.biometryBefore)
            countPostQuantumFailure(.biometry)
            return
        }
        guard before.isFromEarlierBoot(than: bootClock()) else {
            let now = BiometryBefore(blob: before.blob, now: bootClock(), born: before.born)
            if now.boot != PINPolicy.unknownBoot { try? store.update(now.encoded, account: Account.biometryBefore) }
            return
        }
        try? store.delete(Account.biometryBefore)
        guard store.probe(Account.biometryBefore) == .absent else { return }
        clearPostQuantumFailures(.biometry)
        if !before.born.isEmpty, before.born == creationStamp { notePostQuantumCreationLocked(.biometry) }
        notePostQuantumCommittedLocked()
    }

    // MARK: Cofre pos-quantico: o canario entre boots (pentest final, 07/12/2026; docs/cofre-pos-quantico.md §5.7)
    //
    // O problema: a chave ML-KEM de cada embrulho hibrido e a `dataRepresentation` do Secure Enclave, guardada dentro do
    // proprio embrulho. A migracao era automatica (no primeiro PIN certo), sem volta (o slot de antes sai), e conferida so no
    // mesmo processo: nada provava que o chip reabre aquela chave depois de reiniciar. Se nao reabrisse, o PIN certo deixava
    // de abrir o cofre para sempre.
    //
    // A regra: antes da PRIMEIRA gravacao no formato novo de cada tipo de slot, um embrulho de teste (o canario), feito com
    // uma chave ML-KEM do mesmo acesso, tem de abrir num boot diferente do que o gravou. A prova vale para a versao do sistema
    // que o abriu (o canario que atravessou tambem uma atualizacao prova a versao nova). Ate la o cofre fica no formato de
    // antes, que funciona. Dois tipos, porque a chave do rosto tem outro acesso:
    // - `usage` (slots do PIN e miolo do Super Security): o canario e so a camada pos-quantica, conferido em silencio em
    //   qualquer destravar;
    // - `biometry` (rk.bio): o canario e um embrulho hibrido inteiro da `kbio`, e so abre num destravar pelo rosto que ja
    //   acontece (a vigia da mesma sessao), sem pedido a mais.

    /// Os dois acessos da chave ML-KEM (`HybridWrap.Access`), cada um com o seu canario, a sua marca e o seu teto.
    enum PostQuantumClass: CaseIterable {
        case usage, biometry

        var canaryAccount: String { self == .usage ? Account.postQuantumCanary : Account.postQuantumCanaryBiometry }
        var proofAccount: String { self == .usage ? Account.postQuantumProven : Account.postQuantumProvenBiometry }
        var failures: PostQuantumMigration { self == .usage ? .canary : .canaryBiometry }
        var creationAccount: String { self == .usage ? Account.postQuantumCreation : Account.postQuantumCreationBiometry }
    }

    static func postQuantumClass(_ slot: WrapSlot) -> PostQuantumClass { HybridWrap.access(for: slot) == .biometry ? .biometry : .usage }

    /// O boot de agora e o tempo desde ele. Os testes trocam (um Mac nao reinicia no meio do teste).
    var bootClock: @Sendable () -> (boot: [UInt8], uptime: TimeInterval) = { (PINPolicy.bootSession, PINPolicy.uptime) }

    /// O canario gravado. Versao (1) | marcas (1: o bit 0, ja visto em outro boot; o bit 1, ja falhou uma vez fora da versao
    /// do sistema em que nasceu) | boot (16) | tempo desde o boot (8) | SHA-256 do segredo (32) | tamanho da versao do sistema
    /// (2) | versao do sistema | embrulho.
    ///
    /// O boot e o tempo desde ele dizem "este embrulho ja existia naquele instante daquele boot". A cada destravar que nao
    /// prova nada, os dois sao regravados com os de agora (o embrulho e o mesmo): a afirmacao continua verdadeira.
    struct PostQuantumCanary: Equatable {
        static let version: UInt8 = 1
        var crossed: Bool
        /// Nao abriu uma vez, em outro boot e numa versao do sistema que nao e a dele. Pode ter sido passageiro: o canario
        /// fica, e so a segunda falha, depois de outro reinicio, e a que nao recomeca (`settleCanaryLocked`).
        var faltered: Bool
        var boot: [UInt8]
        var uptime: TimeInterval
        let digest: [UInt8]
        let system: Data
        let blob: Data

        init(crossed: Bool = false, faltered: Bool = false, boot: [UInt8], uptime: TimeInterval, digest: [UInt8], system: Data, blob: Data) {
            self.crossed = crossed
            self.faltered = faltered
            self.boot = boot
            self.uptime = uptime
            self.digest = digest
            self.system = system
            self.blob = blob
        }

        init?(_ data: Data) {
            let bytes = [UInt8](data)
            guard bytes.count > 60, bytes[0] == Self.version, bytes[1] <= 3 else { return nil }
            let size = Int(bytes[58]) << 8 | Int(bytes[59])
            guard bytes.count > 60 + size else { return nil }
            crossed = bytes[1] & 1 == 1
            faltered = bytes[1] & 2 == 2
            boot = Array(bytes[2..<18])
            uptime = TimeInterval(bitPattern: bytes[18..<26].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
            digest = Array(bytes[26..<58])
            system = Data(bytes[60..<60 + size])
            blob = Data(bytes[(60 + size)...])
            guard uptime.isFinite, uptime >= 0 else { return nil }
        }

        var encoded: Data {
            var out = Data([Self.version, (crossed ? 1 : 0) | (faltered ? 2 : 0)])
            out.append(contentsOf: boot)
            out.append(contentsOf: uptime.bitPattern.bigEndianByteArray)
            out.append(contentsOf: digest)
            out.append(contentsOf: [UInt8(system.count >> 8), UInt8(system.count & 0xff)])
            out.append(system)
            out.append(blob)
            return out
        }

        /// Agora e outro boot, com certeza: a identidade do boot e outra (as duas conhecidas) E o tempo desde o boot e menor
        /// que o gravado. So a identidade nao basta: no iPhone ela vem do instante do boot, e acertar a hora a mao a muda sem
        /// reiniciar nada (`PINPolicy.bootSession`). O tempo desde o boot so volta atras reiniciando. Boot desconhecido: nao.
        func isFromEarlierBoot(than now: (boot: [UInt8], uptime: TimeInterval)) -> Bool {
            RootKeyVault.isEarlierBoot(boot: boot, uptime: uptime, than: now)
        }
    }

    /// A marca do canario de um tipo de slot. Versao (1) | ja hibrido (1) | a versao do sistema em que o canario provou.
    ///
    /// - A versao do sistema: a de quando o canario ABRIU, depois de reiniciar (nao a de quando nasceu). A prova vale para a
    ///   PRIMEIRA gravacao no formato novo so nessa versao. O canario que atravessou o reinicio e uma atualizacao do sistema
    ///   prova a versao nova (revisao de 08/12/2026: o sistema novo acabou de abrir, depois de reiniciar, uma chave guardada
    ///   pelo de antes; antes ele so era trocado por um novo, e quem so reinicia ao atualizar nunca provava). Com a marca de
    ///   uma versao e o sistema ja em outra, um tipo de slot ainda no formato de antes espera um canario novo.
    /// - `committed`: algum registro em vigor desse tipo ja foi hibrido neste aparelho (inclusive os dos builds de teste de
    ///   antes do canario). Dai em diante esse tipo continua no formato novo sem prova nova: voltar ao de antes seria regredir
    ///   (o `pq.exigido`), e recusar travaria a troca de PIN. O risco nao aumenta: o registro em vigor ja depende da ML-KEM.
    struct PostQuantumProof: Equatable {
        static let version: UInt8 = 1
        var committed: Bool
        var system: Data

        init(committed: Bool, system: Data) {
            self.committed = committed
            self.system = system
        }

        init?(_ data: Data) {
            guard data.count >= 2, data[data.startIndex] == Self.version, data[data.startIndex + 1] <= 1 else { return nil }
            committed = data[data.startIndex + 1] == 1
            system = Data(data.dropFirst(2))
        }

        var encoded: Data { Data([Self.version, committed ? 1 : 0]) + system }
    }

    private var systemStamp: Data { creationStamp }

    /// A marca lida. nil: nao existe. O chaveiro que nao responde, ou que nao le a marca: `unavailable` (nada se decide no
    /// escuro).
    ///
    /// A marca lida e com formato invalido (revisao de 08/12/2026) conta como ausente, mas so quando os registros em vigor
    /// respondem com certeza se esse tipo ja e hibrido (`hybridInForce`; na duvida, `unavailable` como antes): com um registro
    /// hibrido em vigor o formato novo segue liberado por ele, e sem nenhum o canario prova de novo. Antes ela era
    /// `unavailable` para sempre, e nada a regravava: trocar o PIN, ligar o Face ID e o Super Security ficavam recusados. Quem
    /// a apaga e `dropUnreadableProofLocked`, sob a trava; aqui so se le.
    private func readPostQuantumProof(_ kind: PostQuantumClass) throws -> PostQuantumProof? {
        switch store.probe(kind.proofAccount) {
        case .absent: return nil
        case .unknown: throw EnclaveError.unavailable
        case .present:
            guard let data = try? store.read(kind.proofAccount, context: nil) else { throw EnclaveError.unavailable }
            if let proof = PostQuantumProof(data) { return proof }
            _ = try hybridInForce(kind)
            return nil
        }
    }

    /// A marca presente, lida e com formato invalido sai, para o canario provar de novo (ou a anotacao de "ja hibrido" ser
    /// refeita). So com os registros em vigor respondendo com certeza; a que o chaveiro nao le fica como esta.
    private func dropUnreadableProofLocked(_ kind: PostQuantumClass) {
        guard store.probe(kind.proofAccount) == .present, let data = try? store.read(kind.proofAccount, context: nil) else { return }
        let readable = PostQuantumProof(data).map { _ in true } ?? false
        guard !readable, (try? hybridInForce(kind)) != nil else { return }
        try? store.delete(kind.proofAccount)
    }

    private func writePostQuantumProofLocked(_ proof: PostQuantumProof, _ kind: PostQuantumClass) -> Bool {
        if (try? store.update(proof.encoded, account: kind.proofAccount)) == nil {
            try? store.add(proof.encoded, account: kind.proofAccount, protection: .standard, context: nil)
        }
        return (try? store.read(kind.proofAccount, context: nil)) == proof.encoded
    }

    private func notePostQuantumClassCommittedLocked(_ kind: PostQuantumClass) {
        // A marca que nao se le fica como esta: o registro hibrido em vigor ja libera o formato novo sozinho.
        let current: PostQuantumProof?
        do { current = try readPostQuantumProof(kind) } catch { return }
        guard current?.committed != true else { return }
        _ = writePostQuantumProofLocked(PostQuantumProof(committed: true, system: current?.system ?? Data()), kind)
    }

    /// Algum registro em vigor deste tipo ja e hibrido. Leitura estrita: o chaveiro que nao responde, ou um registro que nao se
    /// le, e `unavailable` (na duvida, nunca "nao e hibrido": regravar no formato de antes por causa de um erro de leitura
    /// seria regredir).
    private func hybridInForce(_ kind: PostQuantumClass) throws -> Bool {
        func stored(_ account: String) throws -> Data? {
            switch store.probe(account) {
            case .absent: return nil
            case .unknown: throw EnclaveError.unavailable
            case .present:
                guard let data = try? store.read(account, context: nil) else { throw EnclaveError.unavailable }
                return data
            }
        }
        func slot(_ suffix: String) throws -> Bool? {
            guard let data = try stored(Account.pinKDF + suffix) else { return nil }
            guard let record = SlotRecord(data) else { throw EnclaveError.unavailable }
            return record.hybrid
        }
        switch kind {
        case .biometry:
            // Com o rk.bio de antes guardado, o hibrido ainda nao provou: nao conta como em vigor.
            if try stored(Account.biometryBefore).map({ _ in true }) ?? false { return false }
            return try stored(Account.rootByBiometry).map(HybridWrap.isHybrid) ?? false
        case .usage:
            if try slot("") == true { return true }
            // O pendente so e o slot em vigor sem o principal (a promocao que nao terminou).
            if try slot(Account.pendingSuffix) == true {
                switch store.probe(Account.rootByPIN) {
                case .absent: return true
                case .unknown: throw EnclaveError.unavailable
                case .present: break
                }
            }
            guard let hardened = try stored(Account.rootHardened) else { return false }
            guard let record = try? HardenedRecord.parse(hardened) else { throw EnclaveError.unavailable }
            // Com o rk.and de antes guardado, o hibrido ainda nao provou: nao conta como em vigor.
            if try stored(Account.hardenedBefore).map({ _ in true }) ?? false { return false }
            return record.header.hybrid
        }
    }

    /// Este tipo de slot ja e hibrido neste aparelho: a marca diz que ja foi (`committed`), ou um registro em vigor e. Nao
    /// olha a prova do canario. O chaveiro que nao sabe dizer: `unavailable`.
    private func postQuantumEstablished(_ kind: PostQuantumClass) throws -> Bool {
        if let proof = try readPostQuantumProof(kind), proof.committed { return true }
        return try hybridInForce(kind)
    }

    /// A criacao de chaves desse tipo esta provada na versao do sistema de agora: uma que nasceu nela reabriu num boot
    /// posterior. So le; o chaveiro que nao responde, ou a marca de outra versao: nao.
    ///
    /// A segunda barreira, independente da marca (quinta revisao de 08/12/2026): com a falha definitiva anotada neste build (a
    /// 255 do canario desse tipo, ou a da migracao do slot do PIN ou do rk.and), nunca. Assim a marca que nao saiu quando devia
    /// (o apagar que falhou) nao deixa um hibrido novo nascer numa versao que acabou de mostrar que cria mal.
    func postQuantumCreationProven(_ kind: PostQuantumClass) -> Bool {
        guard postQuantumMigrates, !creationDisproven(kind),
              let data = try? store.read(kind.creationAccount, context: nil) else { return false }
        return !data.isEmpty && data == creationStamp
    }

    /// A falha definitiva (a contagem 255) de alguma migracao desse tipo, anotada neste build do app.
    private func creationDisproven(_ kind: PostQuantumClass) -> Bool {
        if stickyFailure(kind.failures) { return true }
        switch kind {
        // Tambem com a migracao do slot do PIN ou do rk.and no teto comum (3 falhas nesta versao do sistema e neste build, sem a
        // 255): com a guarda parada o plano manda o formato de antes, e nada fica recusado (sexta revisao de 08/12/2026).
        case .usage: return stickyFailure(.pin) || stickyFailure(.hardened) || postQuantumCapped(.pin) || postQuantumCapped(.hardened)
        case .biometry: return false
        }
    }

    /// A chave que nasceu nesta versao do sistema reabriu num boot posterior. Quem chama ja conferiu as duas coisas.
    private func notePostQuantumCreationLocked(_ kind: PostQuantumClass) {
        guard !creationDisproven(kind), (try? store.read(kind.creationAccount, context: nil)) != creationStamp else { return }
        let stamp = creationStamp
        if (try? store.update(stamp, account: kind.creationAccount)) == nil {
            try? store.add(stamp, account: kind.creationAccount, protection: .standard, context: nil)
        }
    }

    /// A criacao desmentida: a marca sai, conferida. Se o apagar nao a tirou, um valor que nunca e versao nenhuma vai por cima.
    private func revokePostQuantumCreationLocked(_ kind: PostQuantumClass) {
        try? store.delete(kind.creationAccount)
        guard store.probe(kind.creationAccount) != .absent else { return }
        try? store.update(Data([0]), account: kind.creationAccount)
    }

    /// Este tipo de slot pode ser gravado no formato novo agora:
    /// - onde o canario nao vale (Android, e os aparelhos sem formato novo), sempre: quem decide e o `upgradesWraps`;
    /// - com a marca dizendo que esse tipo ja foi hibrido, ou com um registro em vigor hibrido (os builds de teste de antes do
    ///   canario): sim, nada regride;
    /// - senao, so com o canario provado nesta versao do sistema (aberto nela, depois de reiniciar).
    /// O chaveiro que nao sabe dizer: `unavailable`.
    func postQuantumAllowed(_ kind: PostQuantumClass) throws -> Bool {
        guard wrapper.postQuantumNeedsBootProof else { return true }
        if let proof = try readPostQuantumProof(kind), proof.committed || (!proof.system.isEmpty && proof.system == systemStamp) { return true }
        return try hybridInForce(kind)
    }

    /// Os embrulhos novos de `slot` saem no formato pos-quantico: o aparelho o grava (`upgradesWraps`) e o cofre o liberou
    /// (`postQuantumAllowed`). E o que decide cada migracao. Na duvida, nao.
    func sealsHybrid(_ slot: WrapSlot) -> Bool {
        guard postQuantumMigrates, wrapper.upgradesWraps(slot) else { return false }
        return (try? postQuantumAllowed(Self.postQuantumClass(slot))) ?? false
    }

    /// O canario deste tipo provou nesta versao do sistema (para os testes). So le.
    func postQuantumProven(_ kind: PostQuantumClass) -> Bool {
        guard let proof = (try? readPostQuantumProof(kind)) ?? nil else { return false }
        return !proof.system.isEmpty && proof.system == systemStamp
    }

    /// O canario parou de ser tentado: o teto de sempre (tres falhas na mesma versao do sistema e no mesmo build), ou a falha
    /// que nao recomeca com o sistema (`stickyCanaryFailure`).
    private func canaryStopped(_ kind: PostQuantumClass) -> Bool {
        postQuantumCapped(kind.failures) || stickyCanaryFailure(kind)
    }

    /// O canario gravado numa versao do sistema nao abriu na seguinte, duas vezes, em dois boots: o que o chip guardou
    /// nao atravessou a atualizacao. E a falha mais grave que o canario ve (um cofre ja migrado teria parado de abrir), e nao
    /// recomeca com a versao do sistema: a contagem 255, que so um build novo do app (ou apagar tudo) desfaz. A primeira
    /// falha so conta no teto comum e o canario fica para o reinicio seguinte (`PostQuantumCanary.faltered`): o chip devolve o
    /// mesmo erro para uma falha passageira, e uma so nao pode parar a protecao de vez (revisao de 08/12/2026).
    private func stickyCanaryFailure(_ kind: PostQuantumClass) -> Bool { stickyFailure(kind.failures) }

    /// A contagem 255 de `migration`, anotada neste build do app.
    private func stickyFailure(_ migration: PostQuantumMigration) -> Bool {
        guard let data = try? store.read(Account.postQuantumFailures + migration.rawValue, context: nil), data.first == UInt8.max else { return false }
        let parts = data.dropFirst().split(separator: 0, maxSplits: 1, omittingEmptySubsequences: false)
        let build = parts.count == 2 ? Data(parts[1]) : Data()
        return build == Data(appBuild.utf8)
    }

    private func noteStickyCanaryFailureLocked(_ kind: PostQuantumClass) {
        let account = Account.postQuantumFailures + kind.failures.rawValue
        let record = Data([UInt8.max]) + failureStamp
        if (try? store.update(record, account: account)) == nil {
            try? store.add(record, account: account, protection: .standard, context: nil)
        }
    }

    /// Algum canario ja falhou nesta versao do sistema e neste build (ou de vez). So le.
    private func canaryFailed(_ kind: PostQuantumClass) -> Bool {
        postQuantumFailureRecord(kind.failures).count > 0 || stickyCanaryFailure(kind)
    }

    /// Depois de cada destravar (e do cadastro, e de ligar o Face ID), sob a trava: cuida dos dois canarios. Nunca lanca, nunca
    /// pede nada na tela, e nunca muda slot nenhum: so grava o canario, a marca e o teto.
    func tendPostQuantumCanaryLocked() {
        guard wrapper.postQuantumNeedsBootProof, postQuantumMigrates else { return }
        PostQuantumClass.allCases.forEach(dropUnreadableProofLocked)
        tendUsageCanaryLocked()
        tendBiometryCanaryLocked()
    }

    /// O canario dos slots do PIN, conferido em silencio (a chave ML-KEM dele so pede o uso, como a dos slots).
    /// - Sem canario: nasce agora.
    /// - De outro boot (com certeza): abre e confere o SHA-256. Certo, a marca `pq.provado` e gravada com a versao do sistema
    ///   de agora e o canario sai, tenha ele nascido nesta versao ou na de antes de uma atualizacao (revisao de 08/12/2026: o
    ///   que atravessou o reinicio e a atualizacao prova mais, nao menos). Errado: `settleCanaryLocked`.
    /// - Do mesmo boot, ou sem como saber (tambem o de outra versao do sistema): nada se prova, e o boot e o tempo do registro
    ///   passam a ser os de agora. So o reinicio comprovado abre o canario.
    private func tendUsageCanaryLocked() {
        let kind = PostQuantumClass.usage
        guard wrapper.upgradesWraps(.pin), !dropSpentCanaryLocked(kind), !canaryStopped(kind) else { return }
        let now = bootClock()
        switch store.probe(kind.canaryAccount) {
        case .unknown:
            return
        case .absent:
            plantCanaryLocked(kind, now: now)
        case .present:
            guard let data = try? store.read(kind.canaryAccount, context: nil) else { return }
            guard var canary = PostQuantumCanary(data) else {
                replaceCanaryLocked(kind, now: now)
                return
            }
            guard canary.isFromEarlierBoot(than: now) else {
                restampCanaryLocked(&canary, kind, now: now)
                return
            }
            let secret: SecureBytes
            do {
                secret = try wrapper.openPostQuantumCanary(canary.blob)
            } catch {
                // A falha passageira nao e falha do chip (revisoes de 08/12/2026), e quem separa as duas e a sonda, nao o tipo do
                // erro: o chip que cria e abre uma chave de teste agora esta respondendo (o aparelho nao esta bloqueado), entao
                // o canario que ele nao reabre conta, venha o erro com o nome que vier. Com o chip sem responder, nada conta no
                // teto e o canario fica como esta, sem carimbo novo; so a linha de Seguranca acende se isso se repetir em tres
                // boots (`notePostQuantumTransientLocked`). Antes, um erro com cara de "bloqueado" nunca contava, para sempre.
                guard postQuantumRespondsLocked() else {
                    notePostQuantumTransientLocked()
                    return
                }
                settleCanaryLocked(kind, canary, opened: false, now: now)
                return
            }
            let opened = secret.withUnsafeBytes { Hash.sha256($0) } == canary.digest
            secret.wipe()
            settleCanaryLocked(kind, canary, opened: opened, now: now)
        }
    }

    /// O formato novo deste tipo ja esta liberado (ou nao da para saber): nao ha canario a cuidar. O que sobrou de uma queda
    /// entre a marca gravada e o canario apagado sai aqui.
    ///
    /// Com o formato liberado e a CRIACAO ainda sem prova nesta versao do sistema (depois de cada atualizacao do iOS), o
    /// canario continua: o que nasce e reabre na versao nova grava a `pq.criacao`, e as regravacoes seguintes voltam a sair
    /// hibridas sem passar pelo formato de antes (quinta revisao de 08/12/2026).
    private func dropSpentCanaryLocked(_ kind: PostQuantumClass) -> Bool {
        guard let spent = try? canarySpent(kind) else { return true }
        guard spent else { return false }
        if store.probe(kind.canaryAccount) == .present { try? store.delete(kind.canaryAccount) }
        return true
    }

    /// Nao ha mais o que o canario prove: o formato novo liberado e a criacao provada nesta versao (ou desmentida neste build).
    private func canarySpent(_ kind: PostQuantumClass) throws -> Bool {
        try postQuantumAllowed(kind) && (postQuantumCreationProven(kind) || creationDisproven(kind))
    }

    /// O desfecho de um canario conferido em outro boot.
    /// - Abriu: a marca com a versao do sistema de agora, e o canario sai. Vale tambem para o que nasceu na versao de antes
    ///   de uma atualizacao: o sistema de agora abriu, depois de reiniciar, o que o chip guardou.
    /// - Nao abriu, na versao em que nasceu: conta no teto, e um novo nasce.
    /// - Nao abriu, fora da versao em que nasceu: na primeira vez conta no teto comum e o canario fica, anotado
    ///   (`faltered`) e com o boot de agora; na segunda, depois de outro reinicio, a falha que nao recomeca
    ///   (`noteStickyCanaryFailureLocked`).
    private func settleCanaryLocked(_ kind: PostQuantumClass, _ canary: PostQuantumCanary, opened: Bool, now: (boot: [UInt8], uptime: TimeInterval)) {
        guard opened else {
            if canary.system == systemStamp {
                countPostQuantumFailure(kind.failures)
            } else if canary.faltered {
                noteStickyCanaryFailureLocked(kind)
            } else {
                // O mesmo embrulho fica, com o boot e o tempo de agora: so um reinicio depois daqui o abre de novo. Um PIN e um
                // rosto seguidos (a calculadora, um envio logo depois de abrir) nunca somam as duas falhas no mesmo instante.
                var kept = canary
                kept.faltered = true
                kept.crossed = false
                if now.boot.count == 16, now.boot != PINPolicy.unknownBoot, now.uptime.isFinite, now.uptime >= 0 {
                    kept.boot = now.boot
                    kept.uptime = now.uptime
                }
                try? store.update(kept.encoded, account: kind.canaryAccount)
                countPostQuantumFailure(kind.failures)
                return
            }
            try? store.delete(kind.canaryAccount)
            if !canaryStopped(kind) { plantCanaryLocked(kind, now: now) }
            return
        }
        let committed = ((try? readPostQuantumProof(kind)) ?? nil)?.committed ?? false
        // A marca gravada e lida de volta; sem ela, o canario fica e o proximo destravar grava.
        guard writePostQuantumProofLocked(PostQuantumProof(committed: committed, system: systemStamp), kind) else { return }
        // O canario que nasceu nesta versao e abriu nela, depois de reiniciar, prova tambem a criacao.
        if canary.system == systemStamp { notePostQuantumCreationLocked(kind) }
        try? store.delete(kind.canaryAccount)
        clearPostQuantumFailures(kind.failures)
        if kind == .usage { clearPostQuantumTransientLocked() }
    }

    /// O canario do rosto: aqui so nasce e anota que atravessou um reinicio. Quem o abre e o destravar pelo rosto
    /// (`dueBiometryCanaryLocked`, `settleBiometryCanaryLocked`). So com o Face ID ligado no modo normal e a `kbio` presente, e
    /// so no iPhone (o embrulho usa a chave publica e nao pede nada).
    private func tendBiometryCanaryLocked() {
        let kind = PostQuantumClass.biometry
        guard securityMode == .normal, !wrapper.biometryWrapAsksFace, wrapper.upgradesWraps(.biometry),
              !dropSpentCanaryLocked(kind), !canaryStopped(kind),
              store.probe(Account.rootByBiometry) == .present, wrapper.probeKey(.biometry) == .present else { return }
        let now = bootClock()
        switch store.probe(kind.canaryAccount) {
        case .unknown:
            return
        case .absent:
            plantCanaryLocked(kind, now: now)
        case .present:
            guard let data = try? store.read(kind.canaryAccount, context: nil) else { return }
            guard var canary = PostQuantumCanary(data) else {
                replaceCanaryLocked(kind, now: now)
                return
            }
            // O que ja atravessou um reinicio espera o proximo rosto como esta. O de outra versao do sistema passa pelo mesmo
            // caminho dos outros: so o reinicio comprovado o deixa pronto para o rosto.
            guard !canary.crossed else { return }
            if canary.isFromEarlierBoot(than: now) {
                // O reinicio visto agora (o Face ID so volta depois do PIN, e ate la o tempo desde o boot pode passar do
                // gravado): fica anotado para o rosto que vier.
                canary.crossed = true
                try? store.update(canary.encoded, account: kind.canaryAccount)
            } else {
                restampCanaryLocked(&canary, kind, now: now)
            }
        }
    }

    /// O canario do rosto que este destravar pelo rosto deve abrir: o que ja atravessou um reinicio (anotado pelo PIN, ou
    /// visto agora), nascido nesta versao do sistema ou na de antes de uma atualizacao. nil: nada a conferir agora.
    private func dueBiometryCanaryLocked() -> PostQuantumCanary? {
        let kind = PostQuantumClass.biometry
        guard wrapper.postQuantumNeedsBootProof, postQuantumMigrates, !wrapper.biometryWrapAsksFace, !canaryStopped(kind),
              (try? canarySpent(kind)) == false,
              let data = try? store.read(kind.canaryAccount, context: nil), let canary = PostQuantumCanary(data) else { return nil }
        guard canary.crossed || canary.isFromEarlierBoot(than: bootClock()) else { return nil }
        return canary
    }

    /// O que o rosto que acabou de abrir o rk.bio viu do canario, na mesma sessao.
    private func settleBiometryCanaryLocked(_ canary: PostQuantumCanary, seen: WatchResult) {
        var opened = false
        if case .opened(let secret) = seen {
            opened = secret.withUnsafeBytes { Hash.sha256($0) } == canary.digest
            secret.wipe()
        }
        settleCanaryLocked(.biometry, canary, opened: opened, now: bootClock())
    }

    /// Um canario novo: 32 bytes sorteados (nao abrem nada), embrulhados com uma chave ML-KEM nova do acesso deste tipo, e o
    /// registro com o SHA-256 deles, o boot e a versao do sistema. Sem identidade de boot, nao nasce (nunca provaria). A falha
    /// de criar conta no teto.
    private func plantCanaryLocked(_ kind: PostQuantumClass, now: (boot: [UInt8], uptime: TimeInterval)) {
        guard now.boot.count == 16, now.boot != PINPolicy.unknownBoot, now.uptime.isFinite, now.uptime >= 0 else { return }
        if kind == .biometry {
            guard store.probe(Account.rootByBiometry) == .present, wrapper.probeKey(.biometry) == .present, !wrapper.biometryWrapAsksFace else { return }
        }
        do {
            let secret = try SecureBytes.random(count: 32)
            defer { secret.wipe() }
            let blob: Data
            switch kind {
            case .usage: blob = try wrapper.sealPostQuantumCanary(secret)
            case .biometry:
                blob = try wrapper.wrap(secret, slot: .biometry, reason: "", postQuantum: true)
                guard HybridWrap.isHybrid(blob) else { throw EnclaveError.unavailable }
            }
            let canary = PostQuantumCanary(boot: now.boot, uptime: now.uptime, digest: secret.withUnsafeBytes { Hash.sha256($0) },
                                           system: systemStamp, blob: blob)
            try store.add(canary.encoded, account: kind.canaryAccount, protection: .standard, context: nil)
        } catch {
            try? store.delete(kind.canaryAccount)
            countPostQuantumFailure(kind.failures)
        }
    }

    private func replaceCanaryLocked(_ kind: PostQuantumClass, now: (boot: [UInt8], uptime: TimeInterval)) {
        try? store.delete(kind.canaryAccount)
        guard store.probe(kind.canaryAccount) == .absent else { return }
        plantCanaryLocked(kind, now: now)
    }

    /// O mesmo embrulho, com o boot e o tempo de agora: ele existe neste instante, e so um reinicio depois daqui prova.
    private func restampCanaryLocked(_ canary: inout PostQuantumCanary, _ kind: PostQuantumClass, now: (boot: [UInt8], uptime: TimeInterval)) {
        guard now.boot.count == 16, now.boot != PINPolicy.unknownBoot, now.uptime.isFinite, now.uptime >= 0 else { return }
        canary.boot = now.boot
        canary.uptime = now.uptime
        try? store.update(canary.encoded, account: kind.canaryAccount)
    }

    /// A protecao pos-quantica parou sem ligar neste aparelho: uma migracao no teto (tres falhas na mesma versao do sistema e
    /// no mesmo build) com o registro dela ainda no formato de antes, ou um canario que nao abriu. O cofre segue no formato de
    /// antes, que funciona, e nada se perdeu; a tela de Seguranca mostra uma linha, sem nada a fazer. Uma versao nova do
    /// sistema ou do app tenta de novo. So le, sem a trava do cofre (a tela pergunta na thread principal).
    public var postQuantumStalled: Bool {
        if wrapper.postQuantumNeedsBootProof {
            if canaryFailed(.usage), (try? postQuantumAllowed(.usage)) != true { return true }
            if canaryFailed(.biometry), store.probe(Account.rootByBiometry) == .present, (try? postQuantumAllowed(.biometry)) != true { return true }
        }
        if wrapper.postQuantumNeedsBootProof, postQuantumTransientStalled { return true }
        switch securityMode {
        case .normal:
            if postQuantumCapped(.pin), slotVersion(suffix: "") == 2, !slotIsHybrid(suffix: "") { return true }
            // A guarda parada com o cofre so no pendente (o principal novo nao reabriu), ou com o slot ja hibrido: a migracao
            // nao termina, e trocar o PIN e ligar o Super Security estao recusados.
            if postQuantumCapped(.pin), store.probe(Account.rootByPIN) == .absent,
               store.probe(Account.rootByPIN + Account.pendingSuffix) == .present { return true }
            if pinRewriteHalted { return true }
            if postQuantumCapped(.biometry), biometrySlotIsUpgraded == false { return true }
        case .hardened:
            if postQuantumCapped(.hardened), let record = try? readHardened(), !record.header.hybrid { return true }
        case .unknown:
            break
        }
        return false
    }

    private var committedPostQuantum: Bool {
        if slotIsHybrid(suffix: "") { return true }
        if store.probe(Account.rootByPIN) == .absent, slotIsHybrid(suffix: Account.pendingSuffix) { return true }
        if store.probe(Account.biometryBefore) == .absent, let bio = try? store.read(Account.rootByBiometry, context: nil),
           HybridWrap.isHybrid(bio) { return true }
        if store.probe(Account.hardenedBefore) == .absent, let record = try? readHardened(), record.header.hybrid { return true }
        return false
    }

    /// O marcador esta gravado (para a tela e os testes). So le.
    var postQuantumRequired: Bool { store.probe(Account.postQuantumRequired) == .present }

    private func postQuantumFailureRecord(_ kind: PostQuantumMigration) -> (count: UInt8, sameSystem: Bool) {
        guard let data = try? store.read(Account.postQuantumFailures + kind.rawValue, context: nil), !data.isEmpty else { return (0, false) }
        let same = Data(data.dropFirst()) == failureStamp
        return (same ? data[data.startIndex] : 0, same)
    }

    /// A migracao `kind` ja falhou `postQuantumFailureCap` vezes nesta versao do sistema e neste build: nao tenta mais, nem
    /// pede rosto.
    func postQuantumCapped(_ kind: PostQuantumMigration) -> Bool {
        postQuantumFailureRecord(kind).count >= Self.postQuantumFailureCap
    }

    /// Uma falha que nao foi o rosto recusado. Numa versao nova do sistema, ou num build novo do app, a contagem recomeca.
    func countPostQuantumFailure(_ kind: PostQuantumMigration) {
        let account = Account.postQuantumFailures + kind.rawValue
        let count = postQuantumFailureRecord(kind).count
        let record = Data([count == UInt8.max ? count : count + 1]) + failureStamp
        if (try? store.update(record, account: account)) == nil {
            try? store.add(record, account: account, protection: .standard, context: nil)
        }
    }

    func clearPostQuantumFailures(_ kind: PostQuantumMigration) {
        try? store.delete(Account.postQuantumFailures + kind.rawValue)
    }

    /// A varredura do Android apagou algum arquivo do cofre: o que segurava a troca da chave dos arquivos pode ter saido, e o
    /// teto dela recomeca. Antes, um orfao recente segurava a troca, fechava o teto e, depois de a varredura apaga-lo, a troca
    /// nunca mais tentava nesta versao do sistema (pentest final, 07/12/2026).
    public func retryStorageRotation() {
        lock.lock(); defer { lock.unlock() }
        clearPostQuantumFailures(.rotationStorage)
    }

    // MARK: Troca da RK depois da limpeza da passphrase antiga (RootKeyRotation.swift)

    /// O que a troca regrava fora dos slots. Montado uma vez, por quem cria o cofre, antes do primeiro uso.
    public var rotationData: RootKeyRotationData? {
        get { lock.lock(); defer { lock.unlock() }; return storedRotationData }
        set { lock.lock(); defer { lock.unlock() }; storedRotationData = newValue }
    }
    private var storedRotationData: RootKeyRotationData?

    /// A marca que pede a troca da RK: gravada pela limpeza da passphrase antiga (`WalletVault.purgePassphrase`, a varredura dos
    /// orfaos do iPhone e a do Android) antes de regravar ou apagar o registro. Ja gravada, nada muda. Sem ela gravada, erro: a
    /// limpeza nao segue.
    public static func requestKeyRotation(in store: any SecretStore) throws {
        switch store.probe(Account.rotationRequest) {
        case .present: return
        case .unknown: throw StoreError.unexpected(errSecIO)
        case .absent: try store.add(Data([1]), account: Account.rotationRequest, protection: .standard, context: nil)
        }
    }

    /// O diario lido; nil sem diario. O chaveiro que nao responde, ou o diario ilegivel: erro.
    private func readRotationJournalLocked() throws -> RotationJournal? {
        switch store.probe(Account.rotationJournal) {
        case .absent: return nil
        case .unknown: throw Failure.storage
        case .present:
            guard let data = try? store.read(Account.rotationJournal, context: nil), let journal = RotationJournal(data) else { throw Failure.storage }
            return journal
        }
    }

    /// O que a troca ja fez, para os testes e o diagnostico. nil: nenhuma troca em andamento. So le.
    var rotationSteps: RotationJournal.Steps? { (try? readRotationJournalLocked())?.steps.subtracting(.records) }
    /// A troca foi pedida e ainda nao comecou. So le.
    var rotationRequested: Bool { store.probe(Account.rotationRequest) == .present }

    /// A troca da RK pedida ou em andamento parou: no teto de falhas (tres na mesma versao do sistema e no mesmo build), ou com
    /// o diario de pe ha mais de 7 dias (um slot que nunca passa nao conta falha nenhuma). A tela de Seguranca mostra uma
    /// linha, sem nada a fazer (nada se perdeu: cada item abre com uma das duas). Uma versao nova do sistema ou do app tenta
    /// de novo. So le, sem a trava do cofre (a tela pergunta na thread principal, e a trava fica presa durante o Argon2).
    public var keyRotationStalled: Bool {
        let journal = store.probe(Account.rotationJournal) == .present
        guard journal || store.probe(Account.rotationRequest) == .present else { return false }
        if postQuantumCapped(.rotation) || postQuantumCapped(.rotationStorage) { return true }
        // O slot do PIN que a troca nao regrava (`pinRewriteHalted`): ela nao termina neste build.
        if journal, securityMode == .normal, pinRewriteHalted,
           let data = try? store.read(Account.rotationJournal, context: nil), let read = RotationJournal(data),
           read.steps.contains(.data), !read.steps.contains(.pin) { return true }
        guard journal, let age = rotationJournalAge else { return false }
        return age > Self.rotationStallAge
    }

    /// Quanto tempo o diario pode ficar de pe antes de a tela dizer que a troca nao terminou.
    static let rotationStallAge: TimeInterval = 7 * 24 * 60 * 60

    /// O relogio de parede da idade do diario (os testes trocam). Nao e confiavel, e nao precisa: so decide uma linha na tela.
    var rotationClock: () -> TimeInterval = { Date().timeIntervalSince1970 }

    /// Ha quantos segundos o diario de agora existe, pela data gravada ao lado dele; nil sem diario, sem a data ou com a data de
    /// outro diario. O relogio atrasado da idade negativa (nunca "parada").
    private var rotationJournalAge: TimeInterval? {
        guard let data = try? store.read(Account.rotationJournal, context: nil), let journal = RotationJournal(data),
              let since = Self.rotationSince(try? store.read(Account.rotationSince, context: nil), of: journal) else { return nil }
        return rotationClock() - since
    }

    private static func rotationSince(_ data: Data?, of journal: RotationJournal) -> TimeInterval? {
        guard let data, data.count == 8 + journal.check.count, Array(data.suffix(journal.check.count)) == journal.check else { return nil }
        return TimeInterval(data.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
    }

    /// A data do diario, gravada uma vez por diario: na criacao dele e, no que ja existia sem ela, na primeira abertura. A data
    /// no futuro (o relogio voltou) e trocada pela de agora. No melhor esforco: sem ela, a linha so aparece pelo teto.
    private func noteRotationSinceLocked(_ journal: RotationJournal) {
        let now = max(rotationClock(), 0)
        if let since = Self.rotationSince(try? store.read(Account.rotationSince, context: nil), of: journal), since <= now { return }
        let seconds = UInt64(now)
        let record = Data((0..<8).map { UInt8(truncatingIfNeeded: seconds >> (8 * UInt64(7 - $0))) }) + Data(journal.check)
        if (try? store.update(record, account: Account.rotationSince)) == nil {
            try? store.add(record, account: Account.rotationSince, protection: .standard, context: nil)
        }
    }

    /// A troca esta em andamento, com os dados ja na RK nova, e `step` ainda falta. Com `rk`, so se ela e a nova.
    private func rotationPendingLocked(_ step: RotationJournal.Steps, rk: SecureBytes?) -> Bool {
        guard let journal = (try? readRotationJournalLocked()) ?? nil, journal.steps.contains(.data), !journal.steps.contains(step) else { return false }
        return rk.map(journal.isNew) ?? true
    }

    /// A troca da RK em andamento, com `rk` a RK nova e o passo `data` ainda fora do diario (a anotacao que falhou depois de os
    /// dados passarem, ou o teto que abriu o app com a nova): nenhum slot e gravado com ela ate o diario saber que os dados ja
    /// estao nela (revisao de 08/12/2026). E o que deixa a volta dos dados segura: ela so roda sem o `data` anotado, e sem ele
    /// nenhum slot embrulha a nova. Antes, a troca de PIN, o Face ID religado ou a migracao do slot punham um slot na nova com
    /// o diario sem o `data`; uma falha de leitura na abertura seguinte por outro slot voltava tudo para a de antes e apagava
    /// o diario, e aquele slot ficava embrulhando uma RK que nao abria mais nada.
    ///
    /// Antes de segurar, tenta anotar: com os metadados e o registro de cada carteira conferidos na nova, o `data` e gravado e
    /// lido de volta. O diario que nao se le segura tambem (na duvida, nenhum slot muda de RK).
    private func rotationHoldsSlotsLocked(_ rk: SecureBytes) -> Bool {
        let journal: RotationJournal
        do {
            guard let read = try readRotationJournalLocked() else { return false }
            journal = read
        } catch {
            return true
        }
        guard journal.isNew(rk), !journal.steps.contains(.data) else { return false }
        confirmRotationDataLocked(journal, new: rk)
        guard let again = (try? readRotationJournalLocked()) ?? nil else { return true }
        return !again.steps.contains(.data)
    }

    /// Um passo feito e conferido por quem chama, com a RK nova (`rk`): vai para o diario. Com outra RK, ou sem diario, nada.
    private func markRotationLocked(_ step: RotationJournal.Steps, rk: SecureBytes) {
        guard var journal = (try? readRotationJournalLocked()) ?? nil, journal.isNew(rk), !journal.steps.contains(step) else { return }
        journal.steps.insert(step)
        try? store.update(journal.encoded, account: Account.rotationJournal)
        // O ultimo slot que faltava (o rosto no proximo Face ID, por exemplo) fecha a troca na hora.
        finishRotationIfDoneLocked(rk: rk)
    }

    /// O que um slot abriu, levado a RK dos dados. Sem diario, a mesma. Com ele: a nova passa; a de antes da a nova pelo diario,
    /// e se os dados ainda nao passaram (a queda no meio), passam agora, so abrindo o app (`opensApp`); fora dele, recusa sem
    /// mudar nada. Uma RK que o diario nao reconhece: recusa. Em toda recusa, `raw` sai zerada.
    private func resolveRootLocked(_ raw: SecureBytes, opensApp: Bool) throws -> SecureBytes {
        let journal: RotationJournal
        do {
            guard let read = try readRotationJournalLocked() else { return raw }
            journal = read
        } catch {
            raw.wipe()
            throw error
        }
        if journal.isNew(raw) {
            // A nova sem o passo `data` anotado (a anotacao que falhou depois de os dados passarem, e um slot ja na nova): sem
            // ele, nenhum passo seguinte anda e o diario nunca sai. Abrindo o app, com tudo da lista conferido na nova, anota.
            if opensApp, !journal.steps.contains(.data) { confirmRotationDataLocked(journal, new: raw) }
            return raw
        }
        guard let new = journal.open(with: raw) else {
            raw.wipe()
            throw Failure.storage
        }
        if journal.steps.contains(.data) {
            // Um slot que ainda abre a RK de antes, com os dados ja na nova: a ultima chance de levar para a chave do indice
            // nova o que o gancho nao conseguiu passar (as credenciais da Cold). Idempotente; a falha nao muda nada.
            if opensApp { storedRotationData?.rotateIndexKeyDependents(from: raw, to: new) }
            raw.wipe()
            return new
        }
        // O teto (revisao de 07/12/2026): a passagem que ja falhou tres vezes nesta versao do sistema, com a volta falhando
        // junto, nao tenta mais, e o app abre sem gravar nada: com a RK que abre os metadados. O diario fica (cada item abre com
        // uma das duas), e uma versao nova do sistema tenta de novo.
        // Vem antes da recusa de quem nao abre o app (pentest final, 07/12/2026): no teto o app abria com a RK de antes, e
        // enviar, trocar, ver as palavras, lacrar e remover recusavam para sempre. Agora, sem o passo `records` anotado (nenhum
        // registro de carteira saiu da RK de antes), eles recebem a mesma RK que abre os metadados. Com `records` anotado os
        // registros podem estar divididos entre as duas: continua recusando, como antes.
        if postQuantumCapped(.rotation) {
            guard opensApp || !journal.steps.contains(.records) else {
                raw.wipe()
                new.wipe()
                throw Failure.storage
            }
            if storedRotationData?.indexSealed(with: new) == true {
                // Com as duas RKs na mao e os metadados ja na nova: o passo `data` que ficou por anotar. Um registro fora da
                // lista que NENHUMA das duas abre (de um cofre anterior) nao segura a anotacao (terceira revisao de 08/12/2026):
                // sem isso, no teto, o `data` nunca era anotado, e trocar o PIN, ligar o Face ID e a guarda recusavam para sempre.
                if opensApp, !journal.steps.contains(.data) { confirmRotationDataLocked(journal, new: new, old: raw) }
                raw.wipe()
                return new
            }
            new.wipe()
            // Quem recebe a RK de antes aqui tambem grava carteira nova com ela, enquanto nenhum registro saiu dela (sem o
            // passo `records`): sem isso, criar ou importar carteira falhava no teto (`WalletVault.holdJournalRoot`).
            if !journal.steps.contains(.records) { storedRotationData?.wallets.holdJournalRoot(journal) }
            return raw
        }
        guard opensApp else {
            raw.wipe()
            new.wipe()
            throw Failure.storage
        }
        // Os dados ainda na RK de antes (ou no meio): terminam de passar, ou voltam todos para ela.
        if try convertRotationDataLocked(journal, old: raw, new: new) {
            raw.wipe()
            return new
        }
        new.wipe()
        return raw
    }

    /// Os registros das carteiras e os metadados para a RK nova, e o passo `data` no diario. Verdadeiro: tudo na nova. Falso:
    /// falhou, tudo voltou para a de antes e o diario saiu (a troca recomeca no proximo PIN, ate o teto). Erro: falhou e a volta
    /// tambem, ou falhou com algum slot ja anotado na RK nova (ai nao ha volta: so a ida, de novo); o diario fica, cada item
    /// abre com uma das duas, e a proxima abertura tenta de novo.
    ///
    /// O passo `data` que nao grava (a anotacao no fim, em silencio) nao segura o destravar: os dados estao na nova e ela e
    /// devolvida. O que fecha esse estado e `rotationHoldsSlotsLocked`: sem o `data` no diario, nenhum slot e gravado com a
    /// nova, entao a volta daqui nunca deixa um slot para tras.
    ///
    /// Os metadados que nenhuma das duas abre, sem registro nenhum que tenha comecado a passar (o passo `records` nao anotado):
    /// tudo esta na de antes, o diario sai e o destravar segue como antes da troca (revisao de 07/12/2026). Antes, a volta
    /// falhava junto, e todo destravar dali em diante tambem. O mesmo para qualquer outro erro da volta com `records` nao
    /// anotado e os metadados ainda abrindo com a de antes.
    private func convertRotationDataLocked(_ journal: RotationJournal, old: SecureBytes, new: SecureBytes) throws -> Bool {
        guard let data = storedRotationData else { throw Failure.storage }
        // Dali em diante so a RK nova grava registro: a permissao do teto sai antes de qualquer coisa passar.
        data.wallets.holdJournalRoot(nil)
        do {
            try data.reencrypt(from: old, to: new, beforeRecords: { try noteRotationRecordsLocked() })
        } catch {
            countPostQuantumFailure(.rotation)
            // Um slot ja anotado na RK nova (ou o diario que nao se le): nunca volta. A volta levaria os dados para a RK de
            // antes e apagaria o diario, e esse slot ficaria embrulhando uma RK que nao abre mais nada: o PIN certo daria
            // erro de armazenamento para sempre (revisao de 08/12/2026). O diario fica de pe, cada item abre com uma das duas,
            // e a proxima abertura termina a ida.
            guard let current = (try? readRotationJournalLocked()) ?? nil,
                  current.steps.isDisjoint(with: [.pin, .biometry, .hardened, .storage]) else { throw Failure.storage }
            do {
                try data.reencrypt(from: new, to: old, beforeRecords: {})
            } catch is RootKeyRotationData.IndexUnreadable where !rotationRecordsMayHaveMovedLocked() {
                // Nenhum registro saiu da RK de antes, e os slots estao todos nela: o diario pode sair.
            } catch where !rotationRecordsMayHaveMovedLocked() && data.indexOpens(rk: old) {
                // Qualquer outro erro da volta (a listagem do chaveiro que falha, por exemplo; pentest final, 07/12/2026), com
                // nenhum registro fora da RK de antes e os metadados ainda nela (ou sem arquivo): nada mudou de chave, e o diario
                // sai do mesmo jeito. Antes ele ficava, e no teto so abrir o app funcionava.
            } catch {
                throw Failure.storage
            }
            // So com a volta dos dados feita (ou nada tendo saido da RK de antes), logo antes de o diario sair: o que o gancho
            // ja tinha levado para a chave do indice nova numa passagem anterior volta junto, no melhor esforco. Antes ele
            // voltava primeiro, sem saber se a volta dos dados ia dar certo: com ela falhando, as credenciais da Cold ficavam
            // na chave de antes e os metadados na nova (revisao de 08/12/2026).
            data.rotateIndexKeyDependents(from: new, to: old)
            try? store.delete(Account.rotationJournal)
            guard store.probe(Account.rotationJournal) == .absent else { throw Failure.storage }
            // A marca volta: a troca continua pedida.
            try? Self.requestKeyRotation(in: store)
            return false
        }
        // Antes de dar os dados por passados: o que mais depende da chave do indice (as credenciais da Cold no iPhone). A falha
        // nao segura a troca: os registros e os metadados ja estao na RK nova, e voltar tudo por causa disso seria pior.
        data.rotateIndexKeyDependents(from: old, to: new)
        var done = journal
        done.steps.formUnion([.records, .data])
        // Sem o passo gravado, a proxima abertura passa tudo de novo (o que ja esta na nova fica), ou, com um slot ja na nova,
        // confere e anota (`confirmRotationDataLocked`): nada se perde.
        try? store.update(done.encoded, account: Account.rotationJournal)
        return true
    }

    /// Antes do primeiro registro regravado: o passo `records` no diario. Sem ele gravado, nenhum registro passa.
    private func noteRotationRecordsLocked() throws {
        guard var current = try readRotationJournalLocked() else { throw Failure.storage }
        guard !current.steps.contains(.records) else { return }
        current.steps.insert(.records)
        try store.update(current.encoded, account: Account.rotationJournal)
    }

    /// Algum registro pode ter saido da RK de antes: o passo `records` anotado, ou o diario que nao se le (na duvida, sim).
    private func rotationRecordsMayHaveMovedLocked() -> Bool {
        guard let current = try? readRotationJournalLocked() else { return true }
        return current.steps.contains(.records)
    }

    /// O passo `data` que faltou anotar: com os metadados e o registro de cada carteira da lista conferidos na RK nova, so le e
    /// anota. Faltou algo, nada muda (o PIN, ainda na de antes, passa os dados pelo caminho da queda).
    ///
    /// `old`: a RK de antes, quando quem chama a tem. Com ela, o registro fora da lista que nenhuma das duas abre nao conta.
    private func confirmRotationDataLocked(_ journal: RotationJournal, new: SecureBytes, old: SecureBytes? = nil) {
        guard let data = storedRotationData, data.listedOpen(with: new, deadWith: old) else { return }
        var done = journal
        done.steps.formUnion([.records, .data])
        try? store.update(done.encoded, account: Account.rotationJournal)
    }

    /// Ao abrir o app com o PIN provado: a troca pedida comeca, e a que esta em andamento avanca no que da sem pedir nada (o slot
    /// do PIN; no iPhone, o rk.bio.novo para o proximo rosto; no Android, a chave dos arquivos) ou, no Super Security, com o rosto
    /// de `hardenedReason`. Devolve a RK dos dados (a nova, se a troca comecou agora); a de entrada, se nao, ou zerada se mudou.
    private func rotateOnOpenLocked(rk: SecureBytes, pin: SecureBytes, hardenedReason: String?, sameEnrollment: Bool) throws -> SecureBytes {
        let current = try startRotationLocked(rk: rk)
        advanceRotationLocked(rk: current, pin: pin, hardenedReason: hardenedReason, sameEnrollment: sameEnrollment)
        return current
    }

    /// 1. A RK nova sorteada e o diario gravado e conferido (lido de volta, aberto com a de antes). O `rk.bio.novo` de antes sai
    ///    antes: ele embrulha a de antes, e nada pode ficar assim sem o diario.
    /// 2. A marca sai (uma limpeza nova depois daqui pede outra troca).
    /// 3. Os dados passam (`convertRotationDataLocked`).
    /// Antes do diario gravado, nada mudou; depois, a RK de antes abre tudo pelo diario.
    private func startRotationLocked(rk old: SecureBytes) throws -> SecureBytes {
        guard store.probe(Account.rotationRequest) == .present, store.probe(Account.rotationJournal) == .absent,
              let data = storedRotationData, !postQuantumCapped(.rotation) else { return old }
        // Os metadados que a RK de agora nao abre (ou cuja lista nao decodifica) nunca entram numa troca: sem eles nao da para
        // saber as carteiras, e a volta nao teria por onde. A marca fica (revisao de 07/12/2026).
        guard data.indexOpens(rk: old) else { return old }
        let staged = Account.rootByBiometry + Account.pendingSuffix
        try? store.delete(staged)
        guard store.probe(staged) == .absent else { return old }
        let new: SecureBytes
        let journal: RotationJournal
        do {
            new = try SecureBytes.random(count: 32)
            journal = try RotationJournal.create(old: old, new: new)
        } catch {
            return old
        }
        do {
            try store.add(journal.encoded, account: Account.rotationJournal, protection: .standard, context: nil)
            guard let back = try store.read(Account.rotationJournal, context: nil), back == journal.encoded,
                  let reread = RotationJournal(back), let check = reread.open(with: old) else { throw Failure.storage }
            let same = Hash.constantTimeEqual(check, new)
            check.wipe()
            guard same else { throw Failure.storage }
        } catch {
            new.wipe()
            countPostQuantumFailure(.rotation)
            try? store.delete(Account.rotationJournal)
            // O diario que nao saiu e o que esta gravado: com ele, a proxima abertura termina pelo caminho da queda.
            return old
        }
        noteRotationSinceLocked(journal)
        try? store.delete(Account.rotationRequest)
        do {
            if try convertRotationDataLocked(journal, old: old, new: new) {
                old.wipe()
                return new
            }
        } catch {
            old.wipe()
            new.wipe()
            throw error
        }
        new.wipe()
        return old
    }

    /// Os slots que ainda embrulham a RK de antes passam para a nova, cada um pelo caminho de sempre, conferido antes do ponto sem
    /// volta dele; o diario anota cada um (`markRotationLocked`, chamado de dentro de cada caminho). Falhou, fica para a proxima.
    private func advanceRotationLocked(rk: SecureBytes, pin: SecureBytes, hardenedReason: String?, sameEnrollment: Bool) {
        guard let journal = (try? readRotationJournalLocked()) ?? nil, journal.isNew(rk), journal.steps.contains(.data) else { return }
        noteRotationSinceLocked(journal)
        switch securityMode {
        case .normal:
            if !journal.steps.contains(.pin) {
                let slots = [Account.rootByPIN, Account.rootByPIN + Account.pendingSuffix].map(store.probe)
                // Com a guarda parada e o slot ja hibrido, o slot do PIN nao e regravado: o passo `pin` fica por fazer (o slot que
                // provou segue abrindo a RK de antes, que o diario leva a nova), e `keyRotationStalled` avisa.
                if slots.contains(.present), !slots.contains(.unknown), !pinRewriteHalted { try? replacePINLocked(rk: rk, newPIN: pin) }
            }
            stageBiometryUpgradeLocked(rk: rk)
        case .hardened:
            if !journal.steps.contains(.hardened), let hardenedReason, sameEnrollment, store.probe(Account.hardenedHold) == .absent {
                try? replaceHardenedLocked(rk: rk, pin: pin, target: nil, confirmReason: hardenedReason)
            }
        case .unknown:
            return
        }
        advanceStorageRotationLocked(rk: rk)
    }

    /// No Android, a chave dos arquivos do cofre, depois dos slots (os itens novos ja nascem nela), e o fim da troca.
    /// Cada tentativa regrava todos os arquivos: um arquivo que o nucleo nao conhece (fora de toda conta) segura a troca para
    /// sempre, e depois de tres falhas na mesma versao do sistema ela para de tentar (`keyRotationStalled` mostra na tela).
    private func advanceStorageRotationLocked(rk: SecureBytes) {
        if store.rotatesStorageKey, rotationPendingLocked(.storage, rk: rk), !postQuantumCapped(.rotationStorage),
           let data = storedRotationData, let wallets = try? data.walletAccounts(rk: rk) {
            if (try? store.rotateStorageKey(accounts: Self.storeAccounts + wallets)) != nil {
                markRotationLocked(.storage, rk: rk)
            } else {
                countPostQuantumFailure(.rotationStorage)
            }
        }
        finishRotationIfDoneLocked(rk: rk)
    }

    /// O ponto sem volta da troca: o diario sai, so com cada slot em vigor conferido na RK nova (o passo dele no diario, ou o slot
    /// ausente) e, no Android, a chave dos arquivos trocada. Daqui em diante a RK de antes nao abre mais nada: o que sobrou dela
    /// no armazenamento (a passphrase antiga, os slots de antes) nao tem mais chave.
    private func finishRotationIfDoneLocked(rk: SecureBytes) {
        guard let journal = (try? readRotationJournalLocked()) ?? nil, journal.isNew(rk), journal.steps.contains(.data) else { return }
        func settled(_ accounts: [String], _ step: RotationJournal.Steps) -> Bool {
            let states = accounts.map(store.probe)
            if states.contains(.unknown) { return false }
            return !states.contains(.present) || journal.steps.contains(step)
        }
        guard settled([Account.rootByPIN, Account.rootByPIN + Account.pendingSuffix], .pin),
              settled([Account.rootByBiometry], .biometry),
              settled([Account.rootHardened], .hardened),
              !store.rotatesStorageKey || journal.steps.contains(.storage) else { return }
        try? store.delete(Account.rotationJournal)
        if store.probe(Account.rotationJournal) == .absent {
            clearPostQuantumFailures(.rotation)
            clearPostQuantumFailures(.rotationStorage)
            try? store.delete(Account.rotationSince)
        }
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
    /// Sob a trava do cofre: a troca do limite nunca roda no meio de uma tentativa de PIN que esta decidindo se apaga.
    public func setWipeAfterErrors(_ threshold: UInt32?) throws {
        lock.lock(); defer { lock.unlock() }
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
            // Com o rk.and de antes guardado, perdido so se ele tambem estiver: o apagar sem as 24 horas nunca e oferecido
            // com um registro que ainda pode abrir (ou sem saber dele).
            switch store.probe(Account.hardenedBefore) {
            case .absent: return true
            case .unknown: return false
            case .present:
                guard let before = hardenedBefore, let old = try? HardenedRecord.parse(before.record) else { return false }
                do {
                    try hardenedPreflight(old)
                    return false
                } catch Failure.hardenedSlotLost {
                    return true
                } catch {
                    return false
                }
            }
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
    static let rootAccounts = [Account.rootHardened, Account.rootByPIN, Account.rootByPIN + Account.pendingSuffix, Account.rootByBiometry,
                               Account.rootByBiometry + Account.pendingSuffix, Account.biometryBefore, Account.hardenedBefore,
                               Account.rotationJournal]

    /// Os embrulhos da RK, para quem esta fora do modulo: com o cofre aberto, ao menos um deles existe. A varredura dos arquivos
    /// do Android (`AndroidVaultFiles.orphans`) confere nele que o nome do arquivo de cada conta sai certo antes de apagar.
    public static var rootSlotAccounts: [String] { rootAccounts }

    /// Toda conta que este cofre grava no armazenamento, com as pendentes (`.novo`) da troca de PIN. A varredura dos arquivos do
    /// Android nunca apaga o arquivo de uma delas. Conta nova no `Account`: entra aqui tambem, e o teste
    /// `contasDoCofreNaVarredura` (ListagemCofreTests) falha se faltar uma conta do `Account` ou uma pendente gravada com o
    /// `pendingSuffix` (o `Account` sao constantes soltas, sem como listar em codigo sem reescrever todo uso).
    public static let storeAccounts: [String] = [
        Account.pinKDF, Account.pinKDF + Account.pendingSuffix,
        Account.pinLength, Account.pinLength + Account.pendingSuffix,
        Account.rootByPIN, Account.rootByPIN + Account.pendingSuffix,
        Account.rootByBiometry, Account.rootByBiometry + Account.pendingSuffix, Account.biometryState, Account.biometryHold, Account.forgotPIN, Account.biometryLost,
        Account.attempts, Account.wipeAfterErrors, Account.pinBoot,
        Account.rootHardened, Account.hardenedState, Account.hardenedHold,
        Account.calculatorMode, Account.calculatorTicket,
        Account.postQuantumRequired,
        Account.postQuantumCanary, Account.postQuantumCanaryBiometry, Account.postQuantumProven, Account.postQuantumProvenBiometry,
        Account.pinHold, Account.biometryBefore, Account.postQuantumTransient,
        Account.postQuantumCreation, Account.postQuantumCreationBiometry, Account.hardenedBefore, Account.biometryStagedBorn,
        Account.rotationRequest, Account.rotationJournal, Account.rotationSince,
    ] + PostQuantumMigration.allCases.map { Account.postQuantumFailures + $0.rawValue }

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
    ///
    /// `hybrid`: so a migracao com a guarda do slot de antes (`startMigrationHoldLocked`) pede o formato novo por conta
    /// propria. Nil: o formato que o cofre decide para este slot (`postQuantumPlan`).
    func writePINSlot(rk: SecureBytes, pin: SecureBytes, kdf: KDFParameters, suffix: String, hybrid requested: Bool? = nil) throws {
        guard store.probe(Account.rootByPIN + suffix) == .absent else { throw Failure.storage }
        // Com a troca da RK esperando o passo `data`, nenhum slot e gravado com a RK nova.
        guard !rotationHoldsSlotsLocked(rk) else { throw Failure.storage }
        let saltBytes = try SecureBytes.random(count: VaultFormat.saltLength)
        let salt = saltBytes.withUnsafeBytes { Array($0) }
        let ap = try Self.pinKey(pin, salt: salt, parameters: kdf)
        defer { ap.wipe() }

        let inner = try Self.sealInner(rk, ap: ap, salt: salt)
        defer { inner.wipe() }
        // Formato 2: a chave do SE deste slot so desembrulha com a senha derivada do PIN.
        let slot = Self.wrapSlot(suffix)
        // O formato, decidido uma vez para este slot e passado ao embrulho (com o `pq.exigido`, nunca o de antes).
        let hybrid = try requested ?? postQuantumPlan(slot)
        let password = Self.devicePassword(ap: ap, salt: salt)
        defer { password.wipe() }
        // Nunca recusa por uma chave que sobrou na etiqueta: com sobra, a chave nova vem com o rotulo, que vai no registro.
        let label = try password.withUnsafeData { try wrapper.createPINKey(slot, password: $0) }
        let blob: Data
        let kdfRecord: Data
        do {
            blob = try password.withUnsafeData { try wrapper.wrap(inner, slot: slot, label: label, password: $0, postQuantum: hybrid) }
            guard HybridWrap.isHybrid(blob) == hybrid else { throw Failure.storage }
            kdfRecord = try SlotRecord.encode(salt: salt, kdf: kdf, label: label, hybrid: hybrid)
        } catch {
            wrapper.deleteKey(slot)
            throw error
        }

        try? store.delete(Account.pinKDF + suffix)
        try? store.delete(Account.pinLength + suffix)
        do {
            // O tamanho vai antes do slot e sai junto se ele falhar: nunca existe um slot
            // de 4 digitos que a tela trate como de 6.
            try store.add(Data([Self.lengthCode(pin)]), account: Account.pinLength + suffix, protection: .standard, context: nil)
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
        let ap = try Self.pinKey(pin, salt: salt, parameters: kdf)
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
    /// `proven`: a P-256 do slot aceitou a senha e a camada pos-quantica por dentro nao abriu (`EnclaveError.pinProven`). So a
    /// guarda do slot de antes usa: nada muda na contagem (a tentativa volta do mesmo jeito).
    private struct PINNotChecked: Error {
        var proven = false
    }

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
        let ap = try Self.pinKey(pin, salt: salt, parameters: record.kdf)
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
        // O registro diz o formato do embrulho, e os dois tem de concordar: um embrulho hibrido com o registro de antes (ou o
        // contrario, ou um embrulho de uma versao mais nova) nao e um que esta versao confira. Nada foi conferido aqui (no
        // Android a leitura nem confere a senha): a tentativa volta, e nunca apaga, com o PIN certo ou errado.
        guard record.hybrid == HybridWrap.isHybrid(blob) else { throw PINNotChecked() }
        guard version == 2 else {
            let inner: SecureBytes
            do { inner = try wrapper.unwrap(blob, slot: .device, reason: nil) } catch EnclaveError.newerFormat { throw PINNotChecked() }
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
        } catch EnclaveError.pinProven {
            // A P-256 aceitou a senha e a camada pos-quantica nao abriu (o PIN esta certo): nunca conta nem apaga (revisoes do
            // cofre pos-quantico de 06/12/2026).
            throw PINNotChecked(proven: true)
        } catch EnclaveError.newerFormat {
            // O embrulho e de uma versao mais nova: tambem nunca conta nem apaga.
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
            if proven, let labeled = try? SlotRecord.encode(salt: salt, kdf: record.kdf, label: opener, hybrid: record.hybrid) {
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
    /// O PIN de 4 ou 6 algarismos, ou o codigo com letras e numeros (`isPasscode`).
    public static func isWellFormed(_ pin: SecureBytes) -> Bool { isDigitPIN(pin) || isPasscode(pin) }

    /// So 4 ou 6 algarismos: o PIN numerico (o teclado de numeros e a calculadora).
    public static func isDigitPIN(_ pin: SecureBytes) -> Bool {
        var digits = pin.withUnsafeBytes { raw in raw.map { $0 &- 0x30 } }
        defer { digits.withUnsafeMutableBytes { if let base = $0.baseAddress { memset_s(base, $0.count, 0, $0.count) } } }
        return PINPolicy.isWellFormed(digits)
    }

    /// O codigo com letras e numeros (07/12/2026): de 4 a 64 bytes visiveis depois do NFKC (`normalizedPIN`), e nao so 4 ou 6
    /// algarismos (esse e o PIN). Os bytes contados sao os que o Argon2 recebe: antes a conta era sobre a NFC, e o Argon2
    /// aplicava a NFKC por cima, entao "①②" passava no minimo de 4 bytes e a chave saia de "12" (pentest final, 07/12/2026).
    /// O que a NFKC leva a 4 ou 6 algarismos (os algarismos de largura inteira, por exemplo) tambem nao e codigo: teria a
    /// chave do PIN de numeros com a forma do codigo.
    public static func isPasscode(_ pin: SecureBytes) -> Bool {
        guard !isDigitPIN(pin) else { return false }
        let normalized = normalizedPIN(pin)
        defer { normalized.wipe() }
        guard !isDigitPIN(normalized) else { return false }
        var bytes = normalized.withUnsafeBytes { raw in Array(raw.bindMemory(to: UInt8.self)) }
        defer { bytes.resetBytes() }
        return PINPolicy.isWellFormedPasscode(bytes)
    }

    /// So algarismos (depois da NFKC, a forma que o Argon2 recebe) e menos de `floor`: o PIN de 4 e o codigo de 4 ou 5
    /// algarismos ("12345"). O piso do Android sem StrongBox (decisao do dono de 07/11/2026 para o PIN, estendida ao codigo so
    /// de algarismos em 07/12/2026): so o cadastro e a troca perguntam; o cofre ja criado continua abrindo. Com qualquer letra
    /// ou simbolo, falso: o codigo nunca e barrado por fraco.
    public static func isDigitsBelow(_ floor: Int, _ pin: SecureBytes) -> Bool {
        let normalized = normalizedPIN(pin)
        defer { normalized.wipe() }
        return normalized.count < floor && normalized.withUnsafeBytes { raw in
            !raw.isEmpty && raw.allSatisfy { (0x30...0x39).contains($0) }
        }
    }

    /// O codigo na forma que o Argon2 recebe, a NFKC do `KeyDerivation.normalized` (a mesma funcao, trecho a trecho, sem a
    /// String do codigo inteiro): o mesmo "e" com acento, digitado composto num teclado e decomposto em outro, da os mesmos
    /// bytes, na criacao e em cada entrada. Nenhuma chave mudou: o Argon2 ja aplicava a NFKC por cima da NFC de antes, e a
    /// NFKC da NFC e a propria NFKC. O PIN de numeros (so ASCII) sai como entrou. Sempre uma copia, que quem chama zera.
    public static func normalizedPIN(_ pin: SecureBytes) -> SecureBytes {
        let normalized = KeyDerivation.normalized(pin)
        // So de ASCII, o `normalized` devolve o proprio objeto: a copia e de quem chama, e o PIN de quem entregou fica.
        guard normalized === pin else { return normalized }
        let out = SecureBytes(capacity: max(pin.count, 1))
        pin.withUnsafeBytes { out.append(contentsOf: $0.bindMemory(to: UInt8.self)) }
        return out
    }

    /// O AP do PIN (o Argon2), sempre do PIN em NFKC: os sete caminhos que derivam passam por aqui.
    static func pinKey(_ pin: SecureBytes, salt: [UInt8], parameters: KDFParameters) throws -> SecureBytes {
        let normalized = normalizedPIN(pin)
        defer { normalized.wipe() }
        return try KeyDerivation.deriveMasterKey(password: normalized, salt: salt, parameters: parameters)
    }

    /// O byte do tamanho gravado ao lado do slot (`pin.digitos`) e no cabecalho do rk.and: 4 ou 6 no PIN; 0 no codigo com
    /// letras, que tem tamanho livre (a tela pede o botao de continuar, e o tamanho nao vai a lugar nenhum).
    static func lengthCode(_ pin: SecureBytes) -> UInt8 { isDigitPIN(pin) ? UInt8(pin.count) : 0 }

    /// O que foi digitado tem a forma do slot (`lengthCode` gravado): o PIN do tamanho dele, ou um codigo com letras. Fora de
    /// forma nunca gasta tentativa.
    static func matches(_ pin: SecureBytes, lengthCode: UInt8) -> Bool {
        lengthCode == 0 ? isPasscode(pin) : isDigitPIN(pin) && pin.count == Int(lengthCode)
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
    /// Formatos 6 e 7 (cofre pos-quantico, 06/12/2026): o 4 e o 5 com o miolo hibrido (`HybridWrap`), cada um com o AAD dele. A
    /// versao anterior do app nao le nenhum dos dois: o cabecalho dela devolve nil, e o rk.and e "armazenamento" antes de contar
    /// tentativa, em vez de ela tentar o miolo novo como ECIES puro e ler o PIN certo como errado.
    static let hybridVersion: UInt8 = 6
    static let hybridAADInfo = Array("escalibur-wallet/v6/rk.and".utf8)
    static let labeledHybridVersion: UInt8 = 7
    static let labeledHybridAADInfo = Array("escalibur-wallet/v7/rk.and".utf8)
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

    /// O miolo e hibrido (formatos 6 e 7).
    var hybrid: Bool { version == Self.hybridVersion || version == Self.labeledHybridVersion }
    var labeled: Bool { version == Self.labeledVersion || version == Self.labeledHybridVersion }

    var byteCount: Int {
        if version == Self.legacyVersion { return Self.legacyLength }
        return labeled ? Self.length + 1 + (label?.count ?? 0) : Self.length
    }

    var encoded: [UInt8] {
        let key: UInt8 = pinKey == .hardenedPINA ? 0 : 1
        let cost = kdf.memoryKiB.bigEndianByteArray + kdf.passes.bigEndianByteArray + [kdf.lanes]
        if version == Self.legacyVersion { return [version, pinLength, key] + salt + cost }
        let base = [version, pinLength, key, faceChange.layerCode] + salt + cost
        guard labeled, let label else { return base }
        return base + [UInt8(label.count)] + [UInt8](label)
    }

    var aad: Data {
        let info: [UInt8]
        switch version {
        case Self.legacyVersion: info = Self.legacyAADInfo
        case Self.labeledVersion: info = Self.labeledAADInfo
        case Self.hybridVersion: info = Self.hybridAADInfo
        case Self.labeledHybridVersion: info = Self.labeledHybridAADInfo
        default: info = Self.aadInfo
        }
        return Data(info + encoded)
    }

    /// Um cabecalho novo: no formato 4, ou no 5 com o rotulo; com o miolo hibrido, no 6 ou no 7.
    init(pinLength: UInt8, pinKey: WrapSlot, faceChange: RootKeyVault.HardenedFaceChange, salt: [UInt8], kdf: KDFParameters, label: Data? = nil,
         hybrid: Bool = false) {
        switch (label == nil, hybrid) {
        case (true, false): version = Self.version
        case (false, false): version = Self.labeledVersion
        case (true, true): version = Self.hybridVersion
        case (false, true): version = Self.labeledHybridVersion
        }
        self.pinLength = pinLength
        self.pinKey = pinKey
        self.faceChange = faceChange
        self.salt = salt
        self.kdf = kdf
        self.label = label
    }

    /// Le os formatos 3 a 7. Camadas fora de {1, 2, 3}: nil.
    init?(_ bytes: [UInt8]) {
        let known = [Self.version, Self.legacyVersion, Self.labeledVersion, Self.hybridVersion, Self.labeledHybridVersion]
        guard let first = bytes.first, known.contains(first) else { return nil }
        let legacy = first == Self.legacyVersion
        guard bytes.count >= (legacy ? Self.legacyLength : Self.length),
              bytes[1] == 0 || PINPolicy.lengths.contains(Int(bytes[1])), bytes[2] <= 1 else { return nil }
        if first == Self.labeledVersion || first == Self.labeledHybridVersion {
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
        // Sem resposta no prazo: `.ready`, como no erro que nao se conhece (o SEP decide).
        return SystemAuthDeadline.shared.read(unknown: BiometryStatus.ready) {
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
    ///
    /// `upgradeReason`: so ao abrir o app (`.openApp`). Com o rk.and de antes do cofre pos-quantico, ele vai para o novo pela
    /// troca no lugar de sempre, conferida com mais um Face ID com este texto (`upgradeHardenedLocked`).
    public func unlockHardened(pin: SecureBytes, reason: String, use: HardenedUse = .operation, upgradeReason: String? = nil) throws -> SecureBytes {
        lock.lock(); defer { lock.unlock() }
        var (rk, same) = try openHardenedLocked(pin: pin, reason: reason, use: use)
        if use == .openApp { rk = try rotateOnOpenLocked(rk: rk, pin: pin, hardenedReason: upgradeReason, sameEnrollment: same) }
        if let upgradeReason, use == .openApp, !rotationPendingLocked(.hardened, rk: nil) {
            upgradeHardenedLocked(rk: rk, pin: pin, sameEnrollment: same, reason: upgradeReason)
        }
        return rk
    }

    /// O rk.and do formato de antes para o novo: a mesma troca no lugar da troca de PIN (`replaceHardenedLocked`, a outra
    /// geracao da chave do PIN, o registro novo aberto com o PIN e o rosto antes do commit). So com o cadastro de rostos
    /// reconhecido e fora da espera do `.wait`. Recusado ou falhou, o rk.and de antes fica e continua abrindo.
    private func upgradeHardenedLocked(rk: SecureBytes, pin: SecureBytes, sameEnrollment: Bool, reason: String) {
        guard sameEnrollment, store.probe(Account.hardenedHold) == .absent, let record = try? readHardened(),
              !record.header.hybrid, sealsHybrid(record.header.pinKey), !postQuantumCapped(.hardened),
              !rotationHoldsSlotsLocked(rk) else { return }
        do {
            if wrapper.postQuantumNeedsBootProof {
                // Com a guarda: o rk.and de antes fica ate o novo abrir num boot posterior. Nunca com a guarda parada numa
                // falha definitiva, com a troca da RK em andamento, nem por cima de outra guarda.
                guard !stickyCanaryFailure(.usage), store.probe(Account.rotationJournal) == .absent,
                      store.probe(Account.rotationRequest) == .absent, store.probe(Account.hardenedBefore) == .absent else { return }
                try startHardenedGuardLocked(rk: rk, pin: pin, reason: reason)
            } else {
                try replaceHardenedLocked(rk: rk, pin: pin, target: nil, confirmReason: reason)
                clearPostQuantumFailures(.hardened)
            }
        } catch {
            // O rosto da conferencia recusado nao conta para o teto.
            if !Self.isCancellation(error) { countPostQuantumFailure(.hardened) }
        }
    }

    // MARK: A guarda do rk.and de antes (quarta revisao de 08/12/2026; docs/cofre-pos-quantico.md §5.9)
    //
    // No Super Security nao existe outro slot. A migracao do rk.and para o formato pos-quantico trocava o registro no lugar: o
    // novo, com uma chave ML-KEM criada na hora, conferido so no mesmo processo, e o de antes sumia. Se o novo nao reabrisse
    // depois de reiniciar, so sobravam as palavras.
    //
    // A regra, a do slot do PIN: o registro de antes fica guardado inteiro (`rk.and.antes`), com a geracao de antes da chave
    // do PIN (a `kand.pin.a` ou `.b` que o registro novo NAO usa; a varredura nao a apaga enquanto ele existe), ate o novo
    // abrir num boot posterior ao da migracao, com certeza. As chaves de fora (o rosto) sao as mesmas dos dois: a politica nao
    // muda na migracao. Nada de novo no chip: as duas geracoes da chave do PIN ja existem para a troca de PIN.
    //
    // O novo que nao abre: so quando o rosto abriu a camada de fora, a chave do PIN aceitou a senha e a camada pos-quantica
    // nao abriu (`PINNotChecked.proven`), o de antes e aberto com o mesmo PIN e o rosto de novo (um pedido a mais). O PIN
    // errado e o rosto recusado nunca chegam ao de antes. Aberto: na primeira vez so anota; na segunda, em outro destravar, o
    // de antes volta a ser o rk.and e a falha e definitiva (a 255). Um registro so sai quando o outro acabou de abrir, naquele
    // destravar, com aquele PIN e aquele rosto.
    //
    // Com o de antes guardado, trocar o PIN, trocar a politica e desligar o modo recusam (`hardenedSettling`), e a troca da RK
    // nao regrava o rk.and: cada um deles precisaria da geracao da chave que o de antes usa. Fora da guarda, toda regravacao
    // do rk.and sai no formato do plano (`postQuantumPlan`): hibrido so com a criacao provada nesta versao do sistema, senao no
    // formato de antes, e a migracao com a guarda recomeca na abertura seguinte do app.

    /// O rk.and de antes. Versao (1) | marcas (1: o bit 0, o novo ja falhou uma vez) | boot (16) | tempo desde o boot (8) |
    /// tamanho da versao do sistema (1) | a versao em que o novo nasceu | o registro de antes inteiro.
    struct HardenedBefore: Equatable {
        static let version: UInt8 = 1
        var faltered: Bool
        /// O bit 1 das marcas: um reinicio ja foi visto (outra identidade de boot) sem provar, porque o app foi aberto com o
        /// tempo desde o boot maior que o do carimbo. So para a tela dizer "abra logo depois de reiniciar".
        var late = false
        var boot: [UInt8]
        var uptime: TimeInterval
        var born: Data
        let record: Data

        init(record: Data, now: (boot: [UInt8], uptime: TimeInterval), born: Data = Data(), faltered: Bool = false) {
            let valid = now.boot.count == 16 && now.uptime.isFinite && now.uptime >= 0
            boot = valid ? now.boot : PINPolicy.unknownBoot
            uptime = valid ? now.uptime : 0
            self.born = Data(born.prefix(255))
            self.record = record
            self.faltered = faltered
        }

        init?(_ data: Data) {
            let bytes = [UInt8](data)
            guard bytes.count > 27, bytes[0] == Self.version, bytes[1] <= 3 else { return nil }
            let size = Int(bytes[26])
            guard bytes.count > 27 + size else { return nil }
            faltered = bytes[1] & 1 == 1
            late = bytes[1] & 2 == 2
            boot = Array(bytes[2..<18])
            uptime = TimeInterval(bitPattern: bytes[18..<26].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
            born = Data(bytes[27..<27 + size])
            record = Data(bytes[(27 + size)...])
            guard uptime.isFinite, uptime >= 0 else { return nil }
        }

        var encoded: Data {
            var out = Data([Self.version, (faltered ? 1 : 0) | (late ? 2 : 0)])
            out.append(contentsOf: boot)
            out.append(contentsOf: uptime.bitPattern.bigEndianByteArray)
            out.append(UInt8(born.count))
            out.append(born)
            out.append(record)
            return out
        }

        func isFromEarlierBoot(than now: (boot: [UInt8], uptime: TimeInterval)) -> Bool {
            RootKeyVault.isEarlierBoot(boot: boot, uptime: uptime, than: now)
        }
    }

    /// O rk.and de antes guardado, para os testes e a tela. So le.
    var hardenedBefore: HardenedBefore? {
        guard let data = try? store.read(Account.hardenedBefore, context: nil) else { return nil }
        return HardenedBefore(data)
    }

    /// Para a tela (so le, sem a trava): trocar o PIN, trocar a politica e desligar o Super Security estao recusados por
    /// `hardenedSettling` ate o proximo reinicio.
    public var hardenedSettling: Bool { securityMode == .hardened && store.probe(Account.hardenedBefore) != .absent }

    /// Com `hardenedSettling`: um reinicio ja foi visto sem contar (o app foi aberto tarde). A tela pede "reinicie e abra o
    /// app logo em seguida" (`Failure.hardenedSettling(openSoonAfterRestart:)`). So le.
    public var hardenedSettlingLate: Bool { hardenedSettling && (hardenedBefore?.late ?? false) }

    private func refuseWhileHardenedSettlesLocked() throws {
        guard store.probe(Account.hardenedBefore) == .absent else {
            throw Failure.hardenedSettling(openSoonAfterRestart: hardenedBefore?.late ?? false)
        }
    }

    /// O de antes que vale para o registro `current` (o gravado no rk.and): `current` hibrido, o de antes no formato de antes,
    /// com a mesma politica e a outra geracao da chave do PIN. O que sobrou sem servir (a queda antes de o novo ser gravado,
    /// o registro estragado) sai. Sem resposta do chaveiro: nil, e nada sai.
    private func usableHardenedBeforeLocked(current: HardenedRecord) -> (before: HardenedBefore, record: HardenedRecord)? {
        guard store.probe(Account.hardenedBefore) == .present, let data = try? store.read(Account.hardenedBefore, context: nil) else { return nil }
        if let before = HardenedBefore(data), let old = try? HardenedRecord.parse(before.record), current.header.hybrid, !old.header.hybrid,
           old.header.faceChange == current.header.faceChange, old.header.pinKey != current.header.pinKey {
            return (before, old)
        }
        try? store.delete(Account.hardenedBefore)
        return nil
    }

    /// O registro novo abriu (PIN e rosto certos), com o de antes guardado.
    /// - Num boot posterior ao da migracao, com certeza: o de antes sai (e a varredura, logo depois, leva a geracao dele da
    ///   chave do PIN). So entao o rk.and conta como hibrido em vigor.
    /// - No mesmo boot, ou sem como saber: o guardado ganha o instante de agora, e a anotacao de falha (se havia) sai.
    private func settleHardenedBeforeOpenedLocked(_ current: HardenedRecord) {
        guard let (before, _) = usableHardenedBeforeLocked(current: current) else { return }
        let now = bootClock()
        guard before.isFromEarlierBoot(than: now) else {
            var stamped = HardenedBefore(record: before.record, now: now, born: before.born)
            // Outra identidade de boot e o tempo desde o boot nao e menor: um reinicio com o app aberto tarde (ou a hora
            // acertada a mao). Nao prova; fica anotado para a tela.
            let rebooted = before.boot != PINPolicy.unknownBoot && stamped.boot != PINPolicy.unknownBoot && !PINPolicy.isSameBoot(before.boot, stamped.boot)
            stamped.late = before.late || rebooted
            if stamped.boot != PINPolicy.unknownBoot {
                try? store.update(stamped.encoded, account: Account.hardenedBefore)
            } else if before.faltered {
                var cleared = before
                cleared.faltered = false
                try? store.update(cleared.encoded, account: Account.hardenedBefore)
            }
            return
        }
        try? store.delete(Account.hardenedBefore)
        guard store.probe(Account.hardenedBefore) == .absent else { return }
        clearPostQuantumFailures(.hardened)
        clearPostQuantumTransientLocked()
        if !before.born.isEmpty, before.born == creationStamp { notePostQuantumCreationLocked(.usage) }
        notePostQuantumCommittedLocked()
    }

    /// O registro novo (`candidate`) nao abriu por dentro, com o rosto e o PIN aceitos por ele: o de antes, aberto com o mesmo
    /// PIN e o rosto de novo. Nil: nao ha de antes que sirva, ou ele nao abriu (o rosto recusado, o PIN que ele nao aceita):
    /// quem chama devolve a tentativa e nada muda.
    ///
    /// Aberto, decide a guarda:
    /// - o chip nao responde agora (nem cria e abre uma chave de teste): pode ser passageiro. Nada muda nem conta no teto;
    /// - a primeira falha: so a anotacao no guardado;
    /// - a segunda, em outro destravar: a falha definitiva e gravada, o de antes volta a ser o rk.and (o `update`, conferido),
    ///   o guardado sai, e o bilhete da calculadora e refeito para ele. A geracao do registro novo sai na varredura seguinte.
    private func recoverHardenedBeforeLocked(candidate: HardenedRecord, pin: SecureBytes, reason: String) -> (opening: HardenedOpening, record: HardenedRecord)? {
        guard let (before, old) = usableHardenedBeforeLocked(current: candidate),
              let opening = try? openHardenedRecord(old, pin: pin, reason: reason) else { return nil }
        if postQuantumMigrates {
            if postQuantumRespondsLocked() {
                guard before.faltered else {
                    var noted = before
                    noted.faltered = true
                    try? store.update(noted.encoded, account: Account.hardenedBefore)
                    return (opening, old)
                }
            } else {
                // O chip sem responder: pode ser passageiro. Mas em tres boots distintos (`postQuantumTransientStalled`) deixa
                // de ser: sem isto, cada abertura pedia dois rostos para sempre, a guarda nunca terminava, e trocar o PIN, a
                // politica e desligar ficavam recusados (sexta revisao de 08/12/2026). O de antes acabou de abrir com este PIN e
                // este rosto: volta por ele.
                notePostQuantumTransientLocked()
                guard postQuantumTransientStalled else { return (opening, old) }
            }
        }
        // Com o interruptor da migracao desligado, nenhuma sonda (ela criaria uma chave) e nenhuma espera: o novo que nao abre
        // volta ao de antes na primeira abertura em que o de antes abre.
        rollBackToHardenedBeforeLocked(before, old: old, pin: pin)
        return (opening, old)
    }

    /// A volta: a falha definitiva gravada, o de antes de novo no rk.and (o `update`, conferido), o guardado fora, e o bilhete
    /// da calculadora refeito para ele. So com o de antes recem-aberto neste destravar. A geracao do registro novo sai na
    /// varredura seguinte. Cada passo e uma gravacao; a queda entre duas deixa um estado que o destravar seguinte termina.
    private func rollBackToHardenedBeforeLocked(_ before: HardenedBefore, old: HardenedRecord, pin: SecureBytes) {
        noteHardenedGuardFailureLocked()
        try? store.update(before.record, account: Account.rootHardened)
        guard (try? store.read(Account.rootHardened, context: nil)) == before.record else { return }
        try? store.delete(Account.hardenedBefore)
        if store.probe(Account.calculatorMode) == .present {
            if (try? writeCalculatorTicketLocked(header: old.header, pin: pin)) == nil { try? store.delete(Account.calculatorTicket) }
        }
    }

    /// O registro `record` e o de antes guardado, e nao o gravado no rk.and: a abertura veio por ele porque uma chave do
    /// registro novo nao existe mais (`hardenedPrepareLocked`). Devolve o guardado.
    private func openedThroughHardenedBeforeLocked(_ record: HardenedRecord) -> HardenedBefore? {
        guard let before = hardenedBefore, before.record == record.encoded,
              let stored = (try? store.read(Account.rootHardened, context: nil)) ?? nil, stored != before.record else { return nil }
        return before
    }

    /// A falha definitiva do rk.and novo: a contagem 255 na migracao do rk.and (nesta versao do sistema e neste build), a falha
    /// que nao recomeca do canario, e a marca do canario sai quando esse tipo de slot ainda nao e hibrido aqui.
    private func noteHardenedGuardFailureLocked() {
        let record = Data([UInt8.max]) + failureStamp
        let account = Account.postQuantumFailures + PostQuantumMigration.hardened.rawValue
        if (try? store.update(record, account: account)) == nil {
            try? store.add(record, account: account, protection: .standard, context: nil)
        }
        noteStickyCanaryFailureLocked(.usage)
        // Um canario plantado nesta versao nao tem mais o que provar neste build.
        try? store.delete(PostQuantumClass.usage.canaryAccount)
        if (try? postQuantumEstablished(.usage)) == false { try? store.delete(PostQuantumClass.usage.proofAccount) }
        revokePostQuantumCreationLocked(.usage)
    }

    /// A migracao do rk.and para o formato novo, com a guarda. A mesma politica e as mesmas chaves de fora; a outra geracao da
    /// chave do PIN.
    /// 1. o registro novo, hibrido, e montado e aberto com o PIN e o rosto (o pedido a mais), sem gravar nada;
    /// 2. o de antes vai para o `rk.and.antes`, gravado e lido de volta;
    /// 3. o `update` do rk.and, e o que ficou gravado decide.
    /// Quedas: antes do 2, so uma chave sem registro, que a varredura leva. Entre o 2 e o 3, o guardado e igual ao rk.and e
    /// sai no proximo destravar. Depois do 3, a guarda esta de pe.
    private func startHardenedGuardLocked(rk: SecureBytes, pin: SecureBytes, reason: String) throws {
        guard let old = try? store.read(Account.rootHardened, context: nil) else { throw Failure.storage }
        let current = try HardenedRecord.parse(old)
        guard !current.header.hybrid else { return }
        let policy = current.header.faceChange
        let nextKey: WrapSlot = current.header.pinKey == .hardenedPINA ? .hardenedPINB : .hardenedPINA
        let state: Data? = (try? store.read(Account.hardenedState, context: nil)) ?? nil
        wrapper.deleteKey(nextKey)
        let record: Data
        do {
            record = try buildHardenedRecord(rk: rk, pin: pin, pinKey: nextKey, faceChange: policy, hybrid: true)
            try verifyHardened(record, pin: pin, reason: reason, matches: rk, state: state)
            let before = HardenedBefore(record: old, now: bootClock(), born: creationStamp).encoded
            try? store.delete(Account.hardenedBefore)
            try store.add(before, account: Account.hardenedBefore, protection: .standard, context: nil)
            guard (try? store.read(Account.hardenedBefore, context: nil)) == before else { throw Failure.storage }
        } catch {
            try? store.delete(Account.hardenedBefore)
            wrapper.deleteKey(nextKey)
            if case Failure.biometryNotConfirmed = error { throw Failure.cancelled }
            throw error is Failure ? error : Failure.storage
        }
        try? store.update(record, account: Account.rootHardened)
        guard let stored = try? store.read(Account.rootHardened, context: nil) else { throw Failure.storage }
        guard stored == record else {
            if stored == old {
                try? store.delete(Account.hardenedBefore)
                wrapper.deleteKey(nextKey)
            }
            throw Failure.storage
        }
        // A chave nova sumiu depois do `update`: o de antes volta, conferido, antes de recusar.
        let label = (try? HardenedRecord.parse(record))?.header.label
        guard wrapper.probeKey(nextKey, label: label) == .present else {
            try? store.update(old, account: Account.rootHardened)
            guard (try? store.read(Account.rootHardened, context: nil)) == old else { throw Failure.storage }
            try? store.delete(Account.hardenedBefore)
            wrapper.deleteKey(nextKey)
            throw Failure.storage
        }
        // O bilhete da calculadora e do cabecalho em vigor.
        if store.probe(Account.calculatorMode) == .present, let header = try? HardenedRecord.parse(record).header {
            if (try? writeCalculatorTicketLocked(header: header, pin: pin)) == nil { try? store.delete(Account.calculatorTicket) }
        }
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
        /// O texto do pedido de rosto, para o segundo pedido da guarda do rk.and de antes (so se o registro novo nao abrir).
        let reason: String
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
        let state = try answeredHardenedDomainState()
        let (middle, watch) = try openHardenedFaceLocked(record, reason: reason)
        let id = UUID()
        let face = PendingFace(id: id, record: record, middle: middle, watch: watch, hold: hold, use: use, reason: reason, state: state,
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
    public func unlockHardened(pin: SecureBytes, face pass: HardenedFacePass, use: HardenedUse, upgradeReason: String? = nil) throws -> SecureBytes {
        lock.lock(); defer { lock.unlock() }
        var (rk, same) = try unlockHardenedFaceLocked(pin: pin, face: pass, use: use)
        if use == .openApp { rk = try rotateOnOpenLocked(rk: rk, pin: pin, hardenedReason: upgradeReason, sameEnrollment: same) }
        if let upgradeReason, use == .openApp, !rotationPendingLocked(.hardened, rk: nil) {
            upgradeHardenedLocked(rk: rk, pin: pin, sameEnrollment: same, reason: upgradeReason)
        }
        return rk
    }

    private func unlockHardenedFaceLocked(pin: SecureBytes, face pass: HardenedFacePass, use: HardenedUse) throws -> (rk: SecureBytes, sameEnrollment: Bool) {
        guard let face = takeFace(id: pass.id) else { throw Failure.biometryNotConfirmed(remainingBeforeWipe: nil) }
        // Vencido, para outro uso (o rosto de abrir o app nao assina) ou com o cadastro de rostos
        // trocado depois do rosto: pede o rosto de novo, sem contar (revisao de seguranca de 01/11/2026).
        // O hash que nao veio no prazo tambem: sem saber se o cadastro e o do rosto, pede o rosto de novo.
        let stateNow: Data?
        do { stateNow = try answeredHardenedDomainState() } catch {
            face.middle.wipe()
            throw Failure.biometryNotConfirmed(remainingBeforeWipe: nil)
        }
        guard PINPolicy.uptime <= face.expires, face.use == use, stateNow == face.state else {
            face.middle.wipe()
            throw Failure.biometryNotConfirmed(remainingBeforeWipe: nil)
        }
        let opened: (rk: SecureBytes, sameEnrollment: Bool)
        do {
            opened = try finishHardenedLocked(record: face.record, hold: face.hold, use: face.use, pin: pin, recoveryReason: face.reason) {
                HardenedOpening(rk: try self.openHardenedMiddle(face.middle, header: face.record.header, pin: pin),
                                middle: face.middle, watch: face.watch)
            }
        } catch {
            face.middle.wipe()
            throw error
        }
        return (try resolveRootLocked(opened.rk, opensApp: use == .openApp), opened.sameEnrollment)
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
        do {
            try hardenedPreflight(record)
        } catch Failure.hardenedSlotLost where store.probe(Account.hardenedBefore) != .absent {
            // Uma chave do registro novo que falta, com o de antes guardado: so e "cofre perdido" se o de antes tambem
            // estiver. Senao e erro de armazenamento, e nada oferece apagar.
            guard let before = hardenedBefore, let old = try? HardenedRecord.parse(before.record) else { throw Failure.storage }
            do { try hardenedPreflight(old) } catch Failure.hardenedSlotLost { throw Failure.hardenedSlotLost } catch { throw Failure.storage }
            // O de antes esta inteiro (as chaves dele existem) e o novo nao abre mais: a abertura segue pelo de antes, com o
            // mesmo PIN e o mesmo rosto, e, aberta, a volta e a de sempre (`finishHardenedLocked`; sexta revisao de 08/12/2026).
            // As mesmas conferencias de `usableHardenedBeforeLocked`: o novo hibrido, o de antes nao, a mesma politica, e outra
            // geracao da chave do PIN.
            guard record.header.hybrid, !old.header.hybrid, old.header.faceChange == record.header.faceChange,
                  old.header.pinKey != record.header.pinKey else { throw Failure.storage }
            return (old, hold)
        }
        return (record, hold)
    }

    /// A RK aberta e se o cadastro de rostos e o que o reforcado conhece: na `.lock`, a
    /// `kand.bio` abriu; na `.wait`, a vigia disse "o mesmo" (ou a espera foi cumprida e a
    /// vigia realinhada); na `.continue`, o hash e o gravado quando a politica passou a valer.
    private func openHardenedLocked(pin: SecureBytes, reason: String, use: HardenedUse, wipes: Bool = true) throws -> (rk: SecureBytes, sameEnrollment: Bool) {
        discardFace()
        let (record, hold) = try hardenedPrepareLocked(use: use)
        // Tamanho nao e segredo; PIN fora de forma nunca gasta tentativa nem pede o rosto.
        guard Self.matches(pin, lengthCode: record.header.pinLength) else { throw Failure.malformedPIN }
        let opened = try finishHardenedLocked(record: record, hold: hold, use: use, pin: pin, wipes: wipes, recoveryReason: reason) {
            try self.openHardenedRecord(record, pin: pin, reason: reason)
        }
        // Com a troca da RK em andamento, o rk.and de antes da a RK nova.
        return (try resolveRootLocked(opened.rk, opensApp: use == .openApp), opened.sameEnrollment)
    }

    /// A tentativa: conta antes de abrir, devolve o que nao chegou a avaliar o PIN, e com a RK
    /// aberta zera o contador e acerta a vigia. `open` faz o rosto e o PIN (uma chamada so) ou
    /// so o PIN (o rosto ja passou em `hardenedFace`). `wipes` falso: a calculadora, que nunca
    /// apaga.
    ///
    /// `recoveryReason`: o texto do segundo pedido de rosto, que so aparece com o rk.and de antes guardado e o registro novo
    /// sem abrir por dentro (`recoverHardenedBeforeLocked`).
    private func finishHardenedLocked(record: HardenedRecord, hold: HardenedHold?, use: HardenedUse, pin: SecureBytes, wipes: Bool = true,
                                      recoveryReason: String? = nil,
                                      open: () throws -> HardenedOpening) throws -> (rk: SecureBytes, sameEnrollment: Bool) {
        let policy = record.header.faceChange
        guard Self.matches(pin, lengthCode: record.header.pinLength) else { throw Failure.malformedPIN }
        let attempts = try rebasedAttemptsLocked()
        let waiting = attempts.remaining()
        guard waiting <= 0 else { throw Failure.throttled(seconds: waiting) }
        let next = AttemptRecord.after(failures: attempts.failures + 1)
        do { try store.update(next.encoded, account: Account.attempts) } catch { throw Failure.storage }

        let opened: HardenedOpening
        // O registro que abriu: o gravado no rk.and, ou o de antes, quando a guarda voltou por ele.
        var active = record
        var recovered = false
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
        } catch let unchecked as PINNotChecked {
            // O rosto abriu a camada de fora, a chave do PIN aceitou a senha e so a camada pos-quantica do miolo nao abriu, com o
            // rk.and de antes guardado: ele e aberto com o mesmo PIN e o rosto de novo (um pedido a mais, so neste caso).
            if unchecked.proven, let recoveryReason, let back = recoverHardenedBeforeLocked(candidate: record, pin: pin, reason: recoveryReason) {
                opened = back.opening
                active = back.record
                recovered = true
            } else {
                // O hardware do PIN nem avaliou a senha (o celular bloqueou no meio): nada foi chutado.
                refundAttemptLocked(to: attempts, counted: next)
                throw Failure.storage
            }
        }
        defer { opened.middle.wipe() }
        try? store.update(AttemptRecord.zero.encoded, account: Account.attempts)
        // O dono provou o PIN: um "Esqueci o PIN" pedido antes perde a validade.
        try? store.delete(Account.forgotPIN)
        recordPINThisBoot()
        // O canario entre boots, antes da migracao do rk.and desta abertura (`upgradeHardenedLocked`).
        tendPostQuantumCanaryLocked()
        // A guarda do rk.and de antes: o registro novo abriu (num boot posterior, o de antes sai).
        if let before = openedThroughHardenedBeforeLocked(record) {
            // Aberto pelo de antes porque uma chave do registro novo sumiu: a volta.
            rollBackToHardenedBeforeLocked(before, old: record, pin: pin)
        } else if !recovered {
            settleHardenedBeforeOpenedLocked(record)
        }
        // O AAD provou o cabecalho: so agora a varredura pode apagar o que ele diz que sobra.
        sweepHardenedKeysLocked(active.header)
        // Voltando pelo de antes sem desfazer a migracao (a primeira falha, o chip sem responder), o rk.and gravado nao e o
        // registro que abriu: a vigia nao e realinhada por cima dele neste destravar.
        // E nunca com o rk.and de antes guardado (ou sem saber dele): a vigia nova nao existiria no registro guardado.
        let stored = (try? store.read(Account.rootHardened, context: nil)) ?? nil
        let inForce = (stored.map { $0 == active.encoded } ?? false) && store.probe(Account.hardenedBefore) == .absent
        switch policy {
        case .lock:
            refreshHardenedState()
            return (opened.rk, true)
        case .continue:
            return (opened.rk, hardenedStateMatches)
        case .wait:
            do {
                return (opened.rk, try settleWatchLocked(active, opened: opened, hold: hold, use: use, realigns: inForce))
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
        do { ap = try Self.pinKey(pin, salt: header.salt, parameters: header.kdf) } catch { throw Failure.storage }
        defer { ap.wipe() }
        return try openHardenedMiddle(middle, header: header, ap: ap)
    }

    /// O mesmo, com o AP ja derivado (a calculadora: um Argon2 so, o do bilhete). Quem chama zera o AP.
    private func openHardenedMiddle(_ middle: SecureBytes, header: HardenedHeader, ap: SecureBytes) throws -> SecureBytes {
        // O cabecalho e o miolo concordam no formato, ou o registro nao e um que esta versao confira (um miolo de uma versao
        // mais nova, por exemplo). Nada foi conferido: a tentativa volta, e nunca apaga.
        guard middle.withUnsafeData({ HybridWrap.isHybrid($0) }) == header.hybrid else { throw PINNotChecked() }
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
        } catch EnclaveError.pinProven {
            // O PIN passou pela P-256 e a camada pos-quantica nao abriu: nunca conta. E o que a guarda do rk.and de antes
            // confere (`recoverHardenedBeforeLocked`).
            throw PINNotChecked(proven: true)
        } catch EnclaveError.newerFormat {
            // O miolo e de uma versao mais nova: nunca conta.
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
    ///
    /// `realigns` falso: o registro que abriu nao e o gravado no rk.and (a guarda voltou pelo de antes): a vigia fica para o
    /// proximo destravar.
    private func settleWatchLocked(_ record: HardenedRecord, opened: HardenedOpening, hold: HardenedHold?, use: HardenedUse,
                                   realigns: Bool = true) throws -> Bool {
        // O hash que nao veio porque o servico de autenticacao nao respondeu no prazo: nao e "o cadastro mudou". Onde a decisao
        // dependeria dele (a vigia sem resposta, ou uma espera a comecar sem saber para que cadastro), recusa com "tente de
        // novo", sem comecar a espera de 24 horas. O hash que o servico respondeu que nao ha continua valendo como antes.
        let (now, silent) = domainReading(hardenedDomainState)
        let changed: Bool
        switch opened.watch {
        case .same?:
            changed = false
        case .unknown?:
            if silent { throw Failure.biometryUnavailable }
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
                if realigns { try? realignWatchLocked(record, middle: opened.middle, state: now) }
                return true
            }
        }
        if silent { throw Failure.biometryUnavailable }
        try startHardenedHold(state: now)
        if use == .operation { throw Failure.biometryHold(seconds: PINPolicy.biometryLossHold) }
        return false
    }

    /// O hash do cadastro de rostos, para quem vai comparar dois deles: sem resposta do servico no prazo, recusa com "tente de
    /// novo". Dois "nao se sabe" seguidos nunca contam como "o mesmo cadastro".
    private func answeredHardenedDomainState() throws -> Data? {
        let reading = domainReading(hardenedDomainState)
        if reading.silent { throw Failure.biometryUnavailable }
        return reading.state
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
    ///
    /// `hybrid`: so a migracao com a guarda (`startHardenedGuardLocked`) pede o formato novo por conta propria. Nil: o do plano
    /// (`postQuantumPlan`).
    private func buildHardenedRecord(rk: SecureBytes, pin: SecureBytes, pinKey: WrapSlot, faceChange: HardenedFaceChange,
                                     hybrid requested: Bool? = nil) throws -> Data {
        // Com a troca da RK esperando o passo `data`, nenhum slot e gravado com a RK nova.
        guard !rotationHoldsSlotsLocked(rk) else { throw Failure.storage }
        let saltBytes = try SecureBytes.random(count: VaultFormat.saltLength)
        let salt = saltBytes.withUnsafeBytes { Array($0) }
        let kdf = pinParameters
        let ap = try Self.pinKey(pin, salt: salt, parameters: kdf)
        defer { ap.wipe() }
        let password = Self.hardenedPassword(ap: ap, salt: salt)
        defer { password.wipe() }
        // Nunca recusa por uma sobra na etiqueta: com sobra, o rotulo da chave nova vai no cabecalho (formato 5), autenticado
        // pelo AAD como o resto dele.
        let label = try password.withUnsafeData { try wrapper.createPINKey(pinKey, password: $0) }
        // O cabecalho diz o formato do miolo antes de ele existir (o AAD da camada interna o autentica): o do aparelho, e o
        // miolo que sair tem de ser dele.
        // Decidido uma vez e passado ao embrulho: o teste da ML-KEM guardado nunca vence entre o cabecalho e o miolo.
        let hybrid = try requested ?? postQuantumPlan(pinKey)
        let header = HardenedHeader(pinLength: Self.lengthCode(pin), pinKey: pinKey, faceChange: faceChange, salt: salt, kdf: kdf, label: label,
                                    hybrid: hybrid)
        let inner = try Self.sealHardenedInner(rk, ap: ap, header: header)
        defer { inner.wipe() }
        var middleData = try password.withUnsafeData {
            try wrapper.wrap(inner, slot: pinKey, label: label, password: $0, postQuantum: hybrid)
        }
        guard HybridWrap.isHybrid(middleData) == header.hybrid else { throw Failure.storage }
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

    /// O rk.and de antes guardado sai primeiro, conferido: se ficou (ou o chaveiro nao sabe dizer), nada mais sai, e devolve
    /// falso. Um guardado que sobrasse ao lado de um Super Security ligado depois passaria por registro de antes dele.
    @discardableResult
    private func discardHardenedLocked() -> Bool {
        try? store.delete(Account.hardenedBefore)
        guard store.probe(Account.hardenedBefore) == .absent else { return false }
        try? store.delete(Account.rootHardened)
        try? store.delete(Account.hardenedState)
        try? store.delete(Account.hardenedHold)
        // O bilhete da calculadora so existe no reforcado: sai junto (a marca do modo fica).
        try? store.delete(Account.calculatorTicket)
        Self.hardenedKeys.forEach(wrapper.deleteKey)
        return true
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
            for account in [Account.rootByBiometry, Account.rootByBiometry + Account.pendingSuffix, Account.biometryBefore, Account.biometryState, Account.biometryHold,
                            Account.biometryLost, Account.postQuantumCanaryBiometry, Account.pinKDF, Account.pinLength,
                            Account.pinKDF + Account.pendingSuffix, Account.pinLength + Account.pendingSuffix, Account.pinHold] {
                try? store.delete(account)
            }
            [WrapSlot.device, .pin, .pinPending, .biometry].forEach(wrapper.deleteKey)
        case .normal:
            guard store.probe(Account.rootHardened) == .absent else { return }
            try? store.delete(Account.hardenedBefore)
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
        // Com o rk.and de antes guardado (ou sem resposta do chaveiro), a outra geracao da chave do PIN e a dele: fica.
        if store.probe(Account.hardenedBefore) == .absent {
            wrapper.deleteKey(header.pinKey == .hardenedPINA ? .hardenedPINB : .hardenedPINA)
        }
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
        // Onde o modo calculadora nao anda junto com o Super Security (Android): com a marca do modo, ou sem saber dela, recusa
        // aqui, sob a trava e antes de qualquer pedido (a recusa da ponte roda fora da trava; pentest final, 07/12/2026).
        if !wrapper.allowsCalculatorTicket {
            guard store.probe(Account.calculatorMode) == .absent else { throw Failure.calculatorModeOn }
        }
        // A promocao que nao terminou (o principal ausente, o pendente em vigor) nao barra: o PIN certo logo abaixo abre o
        // pendente e promove, e a conferencia depois dele decide (revisao 3, MEDIO-1).
        let unpromoted = store.probe(Account.rootByPIN) == .absent && store.probe(Account.rootByPIN + Account.pendingSuffix) == .present
        guard unpromoted || slotVersion(suffix: "") == 2 else { throw Failure.hardenedBlocked(.legacySlot) }
        // A guarda parada numa falha definitiva, com o slot do PIN ja hibrido: o rk.and nasceria hibrido nesta mesma versao e o
        // slot que provou sairia. Recusa antes de pedir o PIN.
        guard !pinRewriteHalted else { throw Failure.postQuantumHeld }
        // A guarda do slot de antes (dois slots com o mesmo PIN) tambem nao barra: o PIN certo logo abaixo a desfaz (`settles`),
        // fica um slot so, e a conferencia depois dele decide.
        switch store.probe(Account.rootByPIN + Account.pendingSuffix) {
        case .absent: break
        case .present: if !unpromoted, !pinHoldInPlace { throw Failure.hardenedBlocked(.changePending) }
        case .unknown: throw Failure.storage
        }
        guard store.probe(Account.rootByBiometry) == .present, wrapper.probeKey(.biometry) == .present else {
            throw Failure.hardenedBlocked(.biometryOff)
        }
        let hold = try biometryHoldRemainingChecked()
        guard hold <= 0 else { throw Failure.biometryHold(seconds: hold) }
        guard hardenedBiometryStatus() == .ready else { throw Failure.hardenedBlocked(.biometryUnavailable) }
        // Sem resposta do servico de autenticacao no prazo, o "pronto" e o hash seriam so o "nao se sabe": recusa, tente de novo.
        guard !authServiceSilent() else { throw Failure.hardenedBlocked(.biometryUnavailable) }
        let stateBefore: Data?
        do { stateBefore = try answeredHardenedDomainState() } catch { throw Failure.hardenedBlocked(.biometryUnavailable) }

        // 1. PIN e o rosto do slot de hoje (A1): prova que o cadastro e o de quando o Face
        //    ID foi ligado, e conta tentativa como sempre.
        let rk = try unlockWithPINAndBiometryLocked(pin: pin, reason: reason, settles: true)
        defer { rk.wipe() }
        // A promocao que nao terminou (so o pendente): so agora, com o PIN e o rosto conferidos.
        if store.probe(Account.rootByPIN) == .absent, store.probe(Account.rootByPIN + Account.pendingSuffix) == .present,
           !rotationHoldsSlotsLocked(rk) {
            try? promotePendingLocked(rk: rk, pin: pin)
        }
        // Sem condicao (revisoes do cofre pos-quantico): a promocao que o PIN acabou de fazer, ou a guarda que ele nao
        // conseguiu desfazer, pode ter deixado um pendente ou um principal que nao e o 2. Ligar por cima daria um Super Security
        // que parece ligado e um slot do PIN que ainda abre. A guarda que ficou (ou que o chaveiro nao sabe dizer) tambem recusa.
        if slotVersion(suffix: "") != 2 || store.probe(Account.rootByPIN + Account.pendingSuffix) != .absent || pinHoldInPlace {
            throw Failure.hardenedBlocked(.changePending)
        }
        try check(rk)
        // 2. Sobras de uma ativacao interrompida: so agora, com o slot do PIN provado vivo. Com um rk.and de antes que nao
        //    sai, nao liga.
        guard discardHardenedLocked() else { throw Failure.storage }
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
            guard try answeredHardenedDomainState() == stateBefore else { throw Failure.biometryChanged }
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
        // O rk.and nasceu da RK de agora; o rk.pin e o rk.bio sairam (com a troca da RK em andamento, ela e a nova).
        markRotationLocked(.hardened, rk: rk)
        // 7. Com o modo calculadora ligado, o bilhete da chave do PIN nova. Falhou: a calculadora
        //    cai no rosto antes do PIN (o estado de defeito do adendo), e nada do commit desfaz.
        if store.probe(Account.calculatorMode) == .present { try? writeCalculatorTicketLocked(header: committed, pin: pin) }
        notePostQuantumCommittedLocked()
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
        try refuseWhileHardenedSettlesLocked()
        let (rk, sameAtOpen) = try openHardenedLocked(pin: pin, reason: reason, use: .operation)
        defer { rk.wipe() }
        try refuseWhileHardenedSettlesLocked()
        var same = sameAtOpen
        // Em "Continuar normal", quem diz se o cadastro e o conhecido e o hash. Sem resposta do servico de autenticacao no
        // prazo, "nao e o mesmo" seria so "nao se sabe": o desligar gravaria a marca de Face ID perdido e a espera de 24 horas
        // sem rosto nenhum ter mudado. Antes de qualquer gravacao: tente de novo (quinta revisao de 08/12/2026).
        //
        // Uma leitura so decide (sexta revisao): a da abertura e descartada nesta politica, e o "mesmo cadastro" e recalculado
        // desta leitura contra o `and.estado` gravado. Antes eram duas, com uma janela entre elas: a primeira sem resposta e a
        // segunda com resposta gravavam a queda do Face ID sem rosto nenhum ter mudado.
        if (try? readHardened())?.header.faceChange == .continue {
            let reading = domainReading(hardenedDomainState)
            if reading.silent { throw Failure.biometryUnavailable }
            let saved = (try? store.read(Account.hardenedState, context: nil)) ?? nil
            if let saved, let now = reading.state { same = saved == now } else { same = false }
        }
        if !same {
            if store.probe(Account.biometryLost) != .present {
                try? store.add(Data([1]), account: Account.biometryLost, protection: .standard, context: nil)
            }
            guard store.probe(Account.biometryLost) == .present else { throw Failure.storage }
        }
        do {
            try writePINSlot(rk: rk, pin: pin, kdf: pinParameters, suffix: "")
            try confirm(pin: pin, suffix: "", matches: rk)
            markRotationLocked(.pin, rk: rk)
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
        var restoreFailure: Error?
        do { try enableBiometryLocked(rk: rk, reason: biometryReason) } catch { restoreFailure = error }
        let restored = restoreFailure == nil
        discardHardenedLocked()
        // Modo calculadora sem o Face ID religado: a calculadora prometeria PIN e rosto e abriria so com o PIN. O modo
        // sai junto, com a presenca que este desligar ja pediu (PIN e rosto); a tela diz.
        // Menos quando a chave do rosto falhou (a camada pos-quantica, por exemplo), sem o dono recusar nada: o modo fica, e a
        // tela mostra o erro. Nao abre buraco: sem o slot do rosto e sem queda, a calculadora so abre com o PIN depois da tela
        // que explica (`biometryNotEnabled` com o aviso), como no estado de defeito de antes; com a queda, como o app sem o modo.
        // O mesmo quando o servico de autenticacao nao respondeu no prazo (`biometryUnavailable`): ninguem recusou nada.
        let keyFailed = (restoreFailure as? Failure) == .biometryKeyFailed || (restoreFailure as? Failure) == .biometryUnavailable
        if !restored, !keyFailed, store.probe(Account.calculatorMode) != .absent { try? clearCalculatorLocked() }
        notePostQuantumCommittedLocked()
        return restored
    }

    /// Troca o PIN no modo reforcado, mantendo a politica e as chaves de fora: a chave do PIN
    /// alterna (a/b), o registro novo e aberto com PIN novo e rosto antes, e o commit e a
    /// troca no lugar do rk.and (atomica). Na espera do `.wait`, recusa.
    public func changeHardenedPIN(currentPIN: SecureBytes, newPIN: SecureBytes, reason: String, confirmReason: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard Self.isWellFormed(newPIN) else { throw Failure.malformedPIN }
        try refusePasscodeWithCalculatorLocked(newPIN)
        try refuseWhileHardenedSettlesLocked()
        let rk = try openHardenedLocked(pin: currentPIN, reason: reason, use: .operation).rk
        defer { rk.wipe() }
        try refuseWhileHardenedSettlesLocked()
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
        try refuseWhileHardenedSettlesLocked()
        let rk = try openHardenedLocked(pin: pin, reason: reason, use: .operation).rk
        defer { rk.wipe() }
        try refuseWhileHardenedSettlesLocked()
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
        // Com o rk.and de antes guardado, a outra geracao da chave do PIN e a dele: nada e regravado ate a guarda terminar.
        try refuseWhileHardenedSettlesLocked()
        guard let old = try? store.read(Account.rootHardened, context: nil) else { throw Failure.storage }
        let current = try HardenedRecord.parse(old)
        let from = current.header.faceChange
        let to = target ?? from
        let nextKey: WrapSlot = current.header.pinKey == .hardenedPINA ? .hardenedPINB : .hardenedPINA
        let born = to.layers.filter { !from.layers.contains($0) }
        let fresh = [nextKey] + born
        let stateBefore = try answeredHardenedDomainState()
        // A vigia que nasce agora acompanha o cadastro de agora; a reaproveitada, o gravado.
        let state: Data? = born.contains(.hardenedBiometry) ? stateBefore : (try? store.read(Account.hardenedState, context: nil)) ?? nil
        wrapper.deleteKey(nextKey)
        let record: Data
        do {
            for slot in born { try wrapper.createKey(slot) }
            record = try buildHardenedRecord(rk: rk, pin: pin, pinKey: nextKey, faceChange: to)
            try verifyHardened(record, pin: pin, reason: confirmReason, matches: rk, state: state)
            if born.contains(.hardenedBiometry) {
                guard try answeredHardenedDomainState() == stateBefore else { throw Failure.biometryChanged }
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
            notePostQuantumCommittedLocked()
            markRotationLocked(.hardened, rk: rk)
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
    /// Formato 2 (cofre pos-quantico, 06/12/2026): o 1 com o embrulho hibrido. A versao anterior do app nao le o 2 e cai no rosto
    /// antes do PIN, em vez de tentar o embrulho novo como ECIES puro e ler o PIN certo como errado.
    static let hybridVersion: UInt8 = 2
    static let headerInfo = Array("escalibur-wallet/v1/and.calc".utf8)

    var pinKey: WrapSlot
    var headerDigest: [UInt8]
    var tokenHash: [UInt8]
    var blob: Data

    static func digest(_ header: HardenedHeader) -> [UInt8] { Hash.sha256(headerInfo + header.encoded) }

    var encoded: Data {
        Data([HybridWrap.isHybrid(blob) ? Self.hybridVersion : Self.version, pinKey == .hardenedPINA ? 0 : 1] + headerDigest + tokenHash) + blob
    }

    init(pinKey: WrapSlot, headerDigest: [UInt8], tokenHash: [UInt8], blob: Data) {
        self.pinKey = pinKey
        self.headerDigest = headerDigest
        self.tokenHash = tokenHash
        self.blob = blob
    }

    init?(_ data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count > 66, bytes[0] == Self.version || bytes[0] == Self.hybridVersion, bytes[1] <= 1 else { return nil }
        let body = Data(bytes[66...])
        // A versao diz o formato do embrulho, e os dois concordam.
        guard HybridWrap.isHybrid(body) == (bytes[0] == Self.hybridVersion) else { return nil }
        pinKey = bytes[1] == 0 ? .hardenedPINA : .hardenedPINB
        headerDigest = Array(bytes[2..<34])
        tokenHash = Array(bytes[34..<66])
        blob = body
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
        var rk: SecureBytes
        do { rk = try unlockLocked(pin: pin, wipes: false, opensApp: true, rotates: false) } catch { throw Self.refusal(error, pinConfirmed: false) }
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
                    return try rotateOnOpenLocked(rk: rk, pin: pin, hardenedReason: nil, sameEnrollment: false)
                case .absent:
                    // O Face ID desligado sem queda (estado de defeito: ligar o modo exige o Face ID, desligar o Face
                    // ID com o modo ligado e recusado, e desligar o Super Security sem religar desliga o modo). O
                    // modo promete PIN e rosto: o PIN abre sozinho so depois de o dono passar pela tela que explica.
                    if takeAcknowledgedCalculatorNotice() { return try rotateOnOpenLocked(rk: rk, pin: pin, hardenedReason: nil, sameEnrollment: false) }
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
                // E um destravar do app (o "=" abre a carteira), como o rosto da tela de bloqueio: `opensApp`. Sem ele, no teto
                // da troca da RK com os registros divididos entre as duas, o rosto recusava aqui e a calculadora nao abria, e a
                // tela de bloqueio normal abria (revisao de 08/12/2026). O PIN logo acima ja passou pelo mesmo caminho.
                check = try unlockWithBiometryLocked(reason: reason, opensApp: true)
            } catch Failure.biometryChanged {
                throw Failure.biometryHold(seconds: (try? biometryHoldRemainingChecked()) ?? PINPolicy.biometryLossHold)
            }
            defer { check.wipe() }
            guard Hash.constantTimeEqual(check, rk) else { throw Failure.storage }
        } catch {
            rk.wipe()
            throw Self.refusal(error, pinConfirmed: true)
        }
        // PIN e rosto conferidos: a troca da RK pedida comeca so agora.
        do { rk = try rotateOnOpenLocked(rk: rk, pin: pin, hardenedReason: nil, sameEnrollment: false) } catch {
            throw Self.refusal(error, pinConfirmed: true)
        }
        // A migracao do rk.bio tambem pela calculadora, com o texto neutro dela (nunca o nome da carteira). No iPhone, o
        // rk.bio.novo que o PIN gravou ja foi conferido por este rosto; no Android, os pedidos da AES nova.
        upgradeBiometryAfterFaceLocked(rk: rk, reason: reason, immediate: false)
        return rk
    }

    private func calculatorHardenedLocked(pin: SecureBytes, reason: String) throws -> SecureBytes {
        discardFace()
        let record: HardenedRecord
        do { record = try readHardened() } catch { throw Self.refusal(error, pinConfirmed: false) }
        let header = record.header
        // Tamanho nao e segredo; PIN fora de forma nunca gasta tentativa nem pede o rosto.
        guard Self.matches(pin, lengthCode: header.pinLength) else {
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
            ap = try Self.pinKey(pin, salt: header.salt, parameters: header.kdf)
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
        tendPostQuantumCanaryLocked()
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
            var rk: SecureBytes
            // O registro que abriu: o gravado, ou o de antes, quando a guarda do rk.and voltou por ele (`recoverHardenedBeforeLocked`:
            // o rosto e a chave do PIN aceitaram, e so a camada pos-quantica do miolo novo nao abriu).
            var active = current
            var opening: HardenedOpening?
            defer { middle.wipe() }
            do {
                let raw: SecureBytes
                do {
                    raw = try openHardenedMiddle(middle, header: header, ap: ap)
                    settleHardenedBeforeOpenedLocked(current)
                } catch let unchecked as PINNotChecked {
                    guard unchecked.proven, let back = recoverHardenedBeforeLocked(candidate: current, pin: pin, reason: reason) else { throw unchecked }
                    raw = back.opening.rk
                    active = back.record
                    opening = back.opening
                }
                rk = try resolveRootLocked(raw, opensApp: true)
            } catch {
                opening?.middle.wipe()
                throw error
            }
            defer { opening?.middle.wipe() }
            sweepHardenedKeysLocked(active.header)
            let stored = (try? store.read(Account.rootHardened, context: nil)) ?? nil
            let inForce = (stored.map { $0 == active.encoded } ?? false) && store.probe(Account.hardenedBefore) == .absent
            // O cadastro de rostos reconhecido, como em `finishHardenedLocked`: so com ele a migracao do rk.and roda.
            let same: Bool
            switch header.faceChange {
            case .lock:
                refreshHardenedState()
                same = true
            case .continue:
                same = hardenedStateMatches
            case .wait:
                do {
                    let seen = opening ?? HardenedOpening(rk: rk, middle: middle, watch: watch)
                    same = try settleWatchLocked(active, opened: seen, hold: hold, use: .openApp, realigns: inForce)
                } catch {
                    rk.wipe()
                    throw error
                }
            }
            // A troca da RK pedida (o rk.and regravado na nova, com o rosto, regrava tambem o and.calc), e a migracao do rk.and
            // tambem pela calculadora, com o texto neutro dela.
            rk = try rotateOnOpenLocked(rk: rk, pin: pin, hardenedReason: reason, sameEnrollment: same)
            if !rotationPendingLocked(.hardened, rk: nil) { upgradeHardenedLocked(rk: rk, pin: pin, sameEnrollment: same, reason: reason) }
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
        let opened: (rk: SecureBytes, sameEnrollment: Bool)
        do {
            opened = try openHardenedLocked(pin: pin, reason: reason, use: .openApp, wipes: false)
        } catch {
            throw Self.refusal(error, pinConfirmed: false)
        }
        let rk: SecureBytes
        do {
            rk = try rotateOnOpenLocked(rk: opened.rk, pin: pin, hardenedReason: reason, sameEnrollment: opened.sameEnrollment)
        } catch {
            throw Self.refusal(error, pinConfirmed: true)
        }
        if !rotationPendingLocked(.hardened, rk: nil) {
            upgradeHardenedLocked(rk: rk, pin: pin, sameEnrollment: opened.sameEnrollment, reason: reason)
        }
        return rk
    }

    // MARK: Ligar e desligar

    /// Liga o modo calculadora com o PIN e o rosto (decisao do dono 7; projeto, "Ligar o modo").
    /// Modo normal: o Face ID tem de estar ligado e vivo, e a presenca e a do A1 (PIN e rosto). Super
    /// Security: PIN e rosto pelo rk.and, e o bilhete `and.calc` gravado e aberto de novo antes da
    /// marca. A marca vem por ultimo: sem ela, nada mudou.
    @discardableResult
    public func enableCalculatorMode(pin: SecureBytes, reason: String) throws -> CalculatorEnableReceipt {
        lock.lock(); defer { lock.unlock() }
        // A calculadora so digita numeros: com o codigo de letras, indisponivel (antes de qualquer pedido).
        try requireDigitPINForCalculatorLocked(pin)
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
            // Antes de qualquer pedido e de gastar tentativa: onde o modo nao anda junto com o Super Security (Android), recusa
            // aqui, sob a trava (a recusa da ponte roda fora dela).
            guard wrapper.allowsCalculatorTicket else { throw Failure.hardenedModeActive }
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
        try requireDigitPINForCalculatorLocked(pin)
        guard securityMode == .hardened else { throw Failure.notHardened }
        guard wrapper.allowsCalculatorTicket else { throw Failure.hardenedModeActive }
        let rk = try unlockHardenedFaceLocked(pin: pin, face: face, use: .operation).rk
        rk.wipe()
        try enableCalculatorHardenedLocked(pin: pin)
        return issueCalculatorReceiptLocked()
    }

    /// O modo calculadora so liga com o PIN de 4 ou 6 algarismos, e falha fechado (revisao de 07/12/2026): o que foi digitado
    /// tem de ser um PIN de numeros (so o codigo de verdade abre o slot, entao o PIN que abre prova o tipo), e o tipo gravado
    /// tem de ser lido sem duvida: o chaveiro que nao responde, um slot sem o tamanho (ou com o 0 do codigo de letras), ou o
    /// rk.and que nao se le recusam. Antes, a sonda que falhava dizia "nao e codigo" e deixava passar.
    private func requireDigitPINForCalculatorLocked(_ pin: SecureBytes) throws {
        guard Self.isDigitPIN(pin) else { throw Failure.calculatorNeedsDigitPIN }
        switch securityMode {
        case .unknown:
            throw Failure.storage
        case .hardened:
            let record: HardenedRecord
            do { record = try readHardened() } catch { throw Failure.storage }
            guard record.header.pinLength != 0 else { throw Failure.calculatorNeedsDigitPIN }
        case .normal:
            var present = false
            for suffix in ["", Account.pendingSuffix] {
                switch store.probe(Account.rootByPIN + suffix) {
                case .absent: continue
                case .unknown: throw Failure.storage
                case .present:
                    present = true
                    guard let length = slotLength(suffix: suffix) else { throw Failure.storage }
                    guard length != 0 else { throw Failure.calculatorNeedsDigitPIN }
                }
            }
            guard present else { throw Failure.notSetUp }
        }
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
        let rk = try unlockHardenedFaceLocked(pin: pin, face: face, use: .operation).rk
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
        // "Disponivel" por falta de resposta no prazo nao e saber: tente de novo.
        guard !authServiceSilent() else { throw Failure.biometryUnavailable }
    }

    private func enableCalculatorHardenedLocked(pin: SecureBytes) throws {
        guard wrapper.allowsCalculatorTicket else { throw Failure.hardenedModeActive }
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
        // Onde o modo nao anda junto com o Super Security (Android), o bilhete nunca e gravado, venha de onde vier o pedido.
        guard wrapper.allowsCalculatorTicket else { throw Failure.hardenedModeActive }
        let ap = try Self.pinKey(pin, salt: header.salt, parameters: header.kdf)
        defer { ap.wipe() }
        let password = Self.hardenedPassword(ap: ap, salt: header.salt)
        defer { password.wipe() }
        let token = try SecureBytes.random(count: 32)
        defer { token.wipe() }
        let hash = token.withUnsafeBytes { Hash.sha256($0) }
        do {
            let plan = try postQuantumPlan(header.pinKey)
            let blob = try password.withUnsafeData {
                try wrapper.wrap(token, slot: header.pinKey, label: header.label, password: $0, postQuantum: plan)
            }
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
