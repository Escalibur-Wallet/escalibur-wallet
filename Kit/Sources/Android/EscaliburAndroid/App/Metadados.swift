import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import Foundation
#if canImport(Android)
import Android
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Os objetos do modulo de chaves, montados uma vez: o cofre do iOS sobre o Keystore.
enum Chaves {
    static let store = KeystoreStore()
    static let wrapper = KeystoreWrapper()
    static let wallets = WalletVault(store: store)
    static let root: RootKeyVault = {
        let vault = RootKeyVault(store: store, wrapper: wrapper)
        // A troca da RK depois da limpeza da passphrase antiga regrava os registros e os metadados (docs/seguranca.md §2.14).
        vault.rotationData = RootKeyRotationData(
            wallets: wallets,
            readIndex: {
                guard let file = MetadataStore.file, FileManager.default.fileExists(atPath: file.path) else { return nil }
                return try Data(contentsOf: file)
            },
            writeIndex: { dados in try MetadataStore.gravarGirado(dados) },
            walletIDs: { plain in (try? JSONDecoder().decode(Metadata.self, from: plain))?.wallets.map(\.id) }
        )
        return vault
    }()
}

/// Tudo que a carteira sabe e nao e segredo, mas e privacidade: nomes, enderecos, xpubs,
/// contatos, ajustes, cache de saldo. Os mesmos campos do iOS (App/Services/Metadata.swift),
/// cifrados com a chave de indice (derivada da RK) num arquivo da pasta sem backup do app.
struct Metadata: Codable, Equatable {
    var version = 1
    var wallets: [WalletMeta] = []
    var selectedWalletID: UUID?
    var settings = Settings()
    var contacts: [Contact] = []
    /// Enderecos para onde esta carteira ja enviou, por rede: o aviso de primeiro envio e a
    /// deteccao de endereco parecido.
    var sentTo: [String: [String]] = [:]
    var balanceCache: [UUID: [String: ChainBalance]] = [:]
    var quoteCache: [String: Quote] = [:]
    var cachedAt: Date?
    /// A hora de cada cotacao do `quoteCache`, pela mesma chave (`LastKnownQuotes`, o mesmo campo do iOS, 15/12/2026).
    /// Opcional para os metadados gravados antes dele (a cotacao sem hora leva a do `cachedAt`).
    var quoteDates: [String: Date]?
    var responsibilityAccepted: Date?
    var responsibilityVersion: Int?
    var customAssets: [Asset]?
    var recognizedTokens: [String: TokenIdentity]?
    var unrecognizedChecks: [String: Date]?
    var bridges: [BridgeRecord]?
    /// As ordens limite da CoW assinadas aqui que a CoW disse ter recusado, ou sem resposta certa
    /// (`SignedOrderRecord`, como no iOS): ate vencer ou a cadeia dizer que terminaram.
    var signedOrders: [SignedOrderRecord]?
    /// As transacoes EVM transmitidas e ainda sem confirmacao, por carteira, rede e conta.
    var pendingEVM: [String: [PendingEVMTransaction]]?
    /// Os envios fora da EVM transmitidos sem resposta certa da rede (`UnsureSend`, a mesma regra do iOS): ate a rede
    /// dizer se sairam, ou o prazo vencer.
    var unsureSends: [UnsureSend]?
    /// c-221 (L2): as trocas EVM sem prazo na cadeia que a poda da fila tirou e que ainda podem executar (`StuckSwaps`, como no
    /// iOS), por umas tres horas. Opcional: os metadados de antes abrem sem ele.
    var stuckSwaps: [StuckSwap]?
    /// O ultimo historico lido de cada carteira, e quando cada rede foi lida.
    var activityCache: [UUID: [CachedActivity]]?
    var activityFetched: [UUID: [String: ActivityFetch]]?
    /// Os tokens fora da lista que ja passaram por uma troca deste aparelho.
    var tradedAssets: [Asset]?
    /// Os tokens fora da lista que cada carteira usou numa troca (`TradedByWallet`, por `Asset.id`): o que entra no total de
    /// cada uma, sem teto, como o `tradedByWallet` do iOS (revisao de 08/12/2026). Nil nos metadados de antes: a abertura migra,
    /// e cada carteira leva a lista `tradedAssets` de entao.
    var tradedByWallet: [UUID: Set<String>]?
    /// As ordens limite que o dono pediu para refazer quando vencer.
    var limitRenewals: [LimitRenewal]?
    /// As gemeas das ordens nas duas (`DualLimitTwin`), como no iOS: o laco entre a da CoW e a da 1inch, o que a rede ja
    /// mostrou e o cancelamento da CoW assinado junto (so cancela aquela ordem).
    var dualTwins: [DualLimitTwin]?
    /// Cada ordem da 1inch assinada aqui (`OneInchOrderRecord`), como no iOS: a lista e o cancelamento na rede saem dela sem
    /// depender da API da 1inch. Opcional para os metadados gravados antes deste campo.
    var oneInchOrders: [OneInchOrderRecord]?
    /// "Renovar todas" (16/12/2026, item 10 da API do Kit, como o `droppedReplacements` do iOS): a troca que o condutor tirou sem
    /// criar a ordem nova, com o motivo, gravada na MESMA gravacao que tira o registro. A lista de ordens mostra ate o dono
    /// dispensar. Nil nos metadados de antes.
    var trocasSoltas: [TrocaSolta]?

    var customTokens: [Asset] { customAssets ?? [] }

    var selectedWallet: WalletMeta? {
        wallets.first { $0.id == selectedWalletID } ?? wallets.first
    }

    /// Os tokens fora da lista que contam no total desta carteira (`WalletTotal`): os que ela usou numa troca.
    func trocados(carteira: UUID) -> Set<String> {
        TradedByWallet.ids(for: carteira, map: tradedByWallet, legacy: (tradedAssets ?? []).map(\.id))
    }

    /// Os metadados de antes do mapa por carteira: cada carteira leva a lista de entao inteira. Devolve se mudou.
    mutating func migrarTrocadosPorCarteira() -> Bool {
        guard let mapa = TradedByWallet.migrated(tradedByWallet, legacy: (tradedAssets ?? []).map(\.id), wallets: wallets.map(\.id))
        else { return false }
        tradedByWallet = mapa
        return true
    }

    /// A troca de `carteira` usou estes ativos: os fora da lista entram na lista (nome, casas e logo para as ordens abertas) e no
    /// mapa da carteira. A porta para o `lembrar` da Troca chamar. O total nao depende do teto da lista.
    mutating func lembrarTrocados(_ ativos: [Asset], carteira: UUID) {
        let fora = ativos.filter { $0.origin != nil }
        guard !fora.isEmpty else { return }
        _ = migrarTrocadosPorCarteira()
        tradedByWallet = TradedByWallet.adding(fora.map(\.id), wallet: carteira, to: tradedByWallet)
        var lista = tradedAssets ?? []
        for ativo in fora where !lista.contains(where: { $0.id == ativo.id }) { lista.insert(ativo, at: 0) }
        tradedAssets = Array(lista.prefix(Self.limiteDosTrocados))
    }

    /// Quantos tokens a lista `tradedAssets` guarda com nome, casas e logo, como no iOS.
    static let limiteDosTrocados = 1_000

    /// A carteira saiu: a entrada dela no mapa, e da lista os tokens que so ela usou.
    mutating func esquecerTrocados(de carteira: UUID) {
        let saida = TradedByWallet.removing(carteira, map: tradedByWallet, legacy: tradedAssets)
        tradedByWallet = saida.map
        tradedAssets = saida.legacy
    }
}

struct WalletMeta: Codable, Equatable, Hashable {
    enum Kind: Codable, Equatable, Hashable {
        case phrase(wordCount: Int)
        case watch(chainID: String)
    }

    enum Origin: String, Codable {
        case created, importedPhrase, importedEnvelope, watch
    }

    let id: UUID
    var name: String
    let kind: Kind
    let origin: Origin
    let createdAt: Date
    var accounts: [DerivedAccount]
    var fingerprint: String?
    var hasPassphrase: Bool
    var backupConfirmedAt: Date?
    var passphraseConfirmedAt: Date?
    /// O "Pedir a passphrase para enviar" de antes. Nao vale mais: desde 05/11/2026 a passphrase nao
    /// fica no cofre, e toda assinatura da carteira com passphrase a pede. Fica so para os metadados
    /// antigos abrirem.
    var passphraseToSend: Bool?
    /// A passphrase que uma versao anterior gravou estava fora de NFKD, e a conta da Cardano dela saiu
    /// dos bytes digitados: restaurada pelas palavras, ela muda. O unico fato sobre a passphrase que
    /// sobra, marcado ao tira-la do cofre (05/11/2026), para o Super Security continuar recusando.
    var legacyCardanoPassphrase: Bool?
    /// A passphrase que uma versao anterior gravou nao dava a raiz da criacao, e saiu do cofre assim mesmo
    /// (05/11/2026): a digitada tambem nao assina nesta versao, e a tela diz isso em vez de contar erro.
    var passphraseUnverified: Bool?
    /// O registro desta carteira com passphrase ja foi conferido sem a passphrase de uma versao anterior, como o
    /// `passphrasePurged` do iOS: o destravar nao decifra mais a entropia dela so para procurar (auditoria de 06/12/2026).
    /// Opcional para os metadados antigos: sem o campo, ainda nao conferido.
    var passphrasePurged: Bool?
    var tronForeignControl: Bool?
    /// Outra chave, conta ou contrato no controle das contas da carteira, por rede (`ForeignControl`; auditoria 8,
    /// 14/11/2026), fora a Tron, que tem a marca propria: o `foreignControl` do iOS. O Receber da rede mostra o aviso, a conta
    /// sai de Minhas carteiras e a revisao avisa. Opcional para os metadados antigos.
    var foreignControl: [String: ForeignControl]?
    /// A ultima conferencia de todas as redes (`ForeignControlCheck`): a do destravar espera um dia.
    var foreignControlCheckedAt: Date?
    /// As redes em que a outra chave no controle ja foi lida de verdade, como no iOS (rodada 6 da auditoria 8).
    var foreignControlRead: Set<String>?
    /// Criada aqui com as palavras escolhidas pelo dono: conferida como a importada (rodada 6 da auditoria 8), como no iOS.
    var chosenWords: Bool?
    /// A versao da carteira TON ja conferida (`TONDiscovery`), como no iOS: uma vez por carteira.
    var tonVersionChecked: Bool?
    var envelopeSealedAt: Date?
    var lastRevealedAt: Date?
    var hiddenAssetIDs: Set<String> = []
    var utxoUsage: [String: UTXOUsage] = [:]
    /// As redes em que esta carteira mandou uma ordem limite a 1inch por este app, marcadas logo antes do envio e nunca tiradas
    /// sozinhas: so nelas a lista de ordens pergunta a 1inch (pentest de 29/11/2026), como o `oneInchChains` do iOS. Opcional para
    /// os metadados antigos.
    var oneInchChains: Set<String>?

    /// A lista de ordens pergunta a 1inch por esta conta nesta rede, como no iOS. As ordens dela ja estao assinadas: vale onde o
    /// contrato existe (`deployed`), tambem com o interruptor desligado, para nao esconder uma ordem viva.
    func usesOneInch(on chain: Chain) -> Bool { OneInchProtocol.deployed(chain) && oneInchChains?.contains(chain.id) == true }

    var isWatchOnly: Bool { if case .watch = kind { return true }; return false }
    var wordsConfirmed: Bool { backupConfirmedAt != nil || origin != .created }
    var passphraseConfirmed: Bool { !hasPassphrase || passphraseConfirmedAt != nil }
    var hasBackup: Bool { wordsConfirmed && passphraseConfirmed }
    var wordCount: Int? { if case .phrase(let count) = kind { return count }; return nil }

    func account(_ chain: Chain) -> DerivedAccount? { accounts.first { $0.chainID == chain.id } }
    /// Outra chave, conta ou contrato no controle da conta desta rede (fora a Tron, que tem a marca propria). Numa rede EVM,
    /// tambem a marca de outra rede EVM: o endereco e a chave sao os mesmos em todas (rodada 2 da auditoria 8), como no iOS.
    func foreignControl(on chain: Chain) -> ForeignControl? {
        if let own = foreignControl?[chain.id] { return own }
        guard chain.family == .evm, let marks = foreignControl else { return nil }
        return Self.evmMarkOrigin(marks).flatMap { marks[$0.id] }
    }
    /// A marca EVM que vale para as outras redes EVM (M1, revisao final de 08/12/2026, como no iOS): a primeira delegacao numa
    /// rede em que o app remove o contrato (`EVMDelegationRevokeEngine.supports`); sem nenhuma, a primeira marca EVM, como
    /// antes. Antes valia sempre a primeira pelo id: o contrato visto numa rede sem remocao fechava todas as EVM e escondia o
    /// botao, mesmo com outra rede marcada onde ele existe.
    static func evmMarkOrigin(_ marks: [String: ForeignControl]) -> Chain? {
        let evm = marks.keys.sorted().compactMap { Chain.find($0) }.filter { $0.family == .evm }
        return evm.first { marks[$0.id]?.kind == .delegation && EVMDelegationRevokeEngine.supports($0) } ?? evm.first
    }
    /// Ja conferida para outra chave no controle, ou criada aqui; a importada nunca conferida nao conta como sua no envio
    /// (rodada 5 da auditoria 8), como no iOS.
    /// Por rede: a sem outra chave para ler conta direto, e a com leitura so depois de lida (rodada 6), como no iOS.
    func controlChecked(on chain: Chain) -> Bool {
        (origin == .created && chosenWords != true) || !ForeignControlCheck.reads(chain) || foreignControlRead?.contains(chain.id) == true
    }
    /// O Receber, o Copiar endereco e os Enderecos dos Ajustes mostram o endereco desta rede, quando nao ha marca de outra chave,
    /// que fecha antes (decisao do dono, 29/11/2026, no lugar da de 15/11/2026), como o `showsReceiveAddress` do iOS: a rede ja
    /// lida na hora; a ainda nao lida depois da espera da conferencia da abertura (`esperou`, ate 3 s), mesmo sem resposta da
    /// rede, com o aviso. A rede desligada nos Ajustes nao e consultada, e espera ser ligada. O Android so tem carteira quente.
    func mostraEndereco(on chain: Chain, esperou: Bool, desligada: Bool) -> Bool {
        isWatchOnly || controlChecked(on: chain) || (esperou && !desligada)
    }
    /// A rede onde a marca de `foreignControl(on:)` foi vista: a propria, ou, numa EVM, a outra EVM marcada (rodada 3).
    func foreignControlOrigin(on chain: Chain) -> Chain? {
        if foreignControl?[chain.id] != nil { return chain }
        guard chain.family == .evm, let marks = foreignControl else { return nil }
        return Self.evmMarkOrigin(marks)
    }
    /// A carteira recebe nesta rede (o `receives(on:)` do iOS): nem a conta da Tron com outra chave, nem, desde a auditoria 8
    /// (14/11/2026, pela regra do dono de sempre a forma mais segura), a de qualquer rede com outra chave ou contrato no controle.
    func recebe(on chain: Chain) -> Bool {
        !(chain.family == .tron && tronForeignControl == true) && foreignControl(on: chain) == nil
    }
}

extension Array where Element == WalletMeta {
    /// Outra carteira deste aparelho com o mesmo endereco nesta rede, e nele a marca de outra chave no controle: a so de
    /// observacao desse endereco (ou outra carteira com ele) tambem nao recebe por ele (pedido do dono, 15/11/2026, a forma mais
    /// segura), como o `markedElsewhere` do iOS.
    func marcadaEmOutra(_ carteira: WalletMeta, on chain: Chain) -> WalletMeta? {
        guard let endereco = carteira.account(chain)?.address else { return nil }
        return donaMarcada(de: endereco, on: chain, exceto: carteira.id)
    }

    /// Como o endereco esta gravado em cada carteira deste aparelho com a mesma conta (`Address.canonicalRecipient`; numa EVM, em
    /// qualquer EVM), mais ele mesmo: a copia da TON so de observacao em EQ ou crua sai junto com a marca (revisao de
    /// seguranca de 15/11/2026), como o `addressForms` do iOS.
    func formas(de endereco: String, on chain: Chain) -> Set<String> {
        guard let alvo = Address.canonicalRecipient(endereco, chain: chain) else { return [endereco] }
        var saida: Set<String> = [endereco]
        for conta in flatMap(\.accounts) {
            guard let outra = Chain.find(conta.chainID) else { continue }
            let mesma = chain.family == .evm
                ? outra.family == .evm && conta.address.lowercased() == alvo
                : outra.id == chain.id && Address.canonicalRecipient(conta.address, chain: chain) == alvo
            if mesma { saida.insert(conta.address) }
        }
        return saida
    }

    /// A carteira deste aparelho dona de `endereco` nesta rede, com a marca de outra chave no controle nela (`recebe`): receber
    /// nesse endereco, ou enviar para ele de outra carteira, e depositar numa conta que quem controla a outra chave leva
    /// (15/11/2026), como o `markedOwner` do iOS. Pela identidade canonica (`Address.canonicalRecipient`): a TON so de observacao
    /// fica gravada como foi digitada. Numa EVM, o endereco de qualquer EVM, como a marca.
    func donaMarcada(de endereco: String, on chain: Chain, exceto: UUID? = nil) -> WalletMeta? {
        guard let alvo = Address.canonicalRecipient(endereco, chain: chain) else { return nil }
        let evm = chain.family == .evm
        return first { outra in
            guard outra.id != exceto, !outra.recebe(on: chain) else { return false }
            if evm {
                return outra.accounts.contains { Chain.find($0.chainID)?.family == .evm && $0.address.lowercased() == alvo }
            }
            return outra.account(chain).flatMap { Address.canonicalRecipient($0.address, chain: chain) } == alvo
        }
    }
}

struct Contact: Codable, Equatable, Hashable {
    let id: UUID
    var name: String
    var chainID: String
    var address: String
    var tag: String?
}

struct Settings: Codable, Equatable {
    /// A moeda dos precos ("brl", "usd", "eur"). Quem instala comeca na da regiao do aparelho.
    var currency: String = Settings.regionCurrency
    /// A unidade escolhida em Ativos ("brl", "usd", "eur", "btc"). Nil: a moeda do app.
    var totalUnit: String?
    var favoriteCoins: [String]?
    var hideBalances = false
    var biometryEnabled = false
    var autoLockSeconds: Int = 60
    var disabledChainIDs: Set<String> = []
    var mevProtection = true
    /// As palavras no teclado proprio. No Android ele e o padrao (nil vale ligado): o teclado
    /// do sistema pode ser de terceiros e aprender o que se digita.
    var ownKeyboard: Bool?
    /// Conferir o endereco em todo envio: os 6 ultimos caracteres do destino, lidos na fonte.
    /// Nil: desligado, o padrao; no Super Security vale ligado. Desligar pede o PIN.
    var confirmEveryAddress: Bool?
    var completedSends: Int?
    var passphraseGuard: PassphraseGuard?
    /// A conta de passphrases erradas de cada carteira, pelo id (revisao de seguranca de 24/10/2026):
    /// acertar a passphrase de uma carteira zera so a dela. A conta unica de antes passa para cada
    /// carteira na primeira vez que a conta e tocada.
    var passphraseGuards: [String: PassphraseGuard]?

    static var regionCurrency: String {
        switch Locale.current.currency?.identifier {
        case "BRL": return "brl"
        case "EUR": return "eur"
        default: return "usd"
        }
    }

    /// Escolhe a unidade em Ativos, e com ela a moeda dos precos. Devolve se a moeda mudou.
    @discardableResult
    mutating func choose(_ unit: String) -> Bool {
        totalUnit = unit
        let fetch = unit == "btc" ? "usd" : unit
        guard currency != fetch else { return false }
        currency = fetch
        return true
    }
}

/// O arquivo de metadados, cifrado, na pasta sem backup do app (a que o Kotlin passa ao abrir).
enum MetadataStore {
    nonisolated(unsafe) static var directory: URL?

    static var file: URL? { directory?.appendingPathComponent("metadados.bin") }

    static func load(key: SymmetricKey) throws -> Metadata {
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return Metadata() }
        let sealed = try Data(contentsOf: file)
        let plain = try IndexCipher.open(sealed, key: key)
        return try JSONDecoder().decode(Metadata.self, from: plain)
    }

    /// Uma gravacao dos metadados por vez, tambem a da troca da RK (`gravarGirado`), como o `MetadataStore.lock` do iOS.
    private static let trava = NSLock()

    /// Grava por cima so do arquivo que esta chave abre (revisao de 07/12/2026): uma sessao com a chave de antes da troca da RK
    /// (o destravar que correu junto, a copia aberta antes) nao apaga os metadados que a troca regravou com a nova. Recusa com
    /// `Sessao.Falha.travada`, e nada muda no disco. `substituindo`: o cadastro do PIN, que comeca do zero por cima do que
    /// sobrou de um cofre anterior.
    static func save(_ metadata: Metadata, key: SymmetricKey, substituindo: Bool = false) throws {
        guard let directory, let file else { throw Sessao.Falha.semPasta }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let plain = try JSONEncoder().encode(metadata)
        try trava.withLock {
            var atual: Data?
            if !substituindo, FileManager.default.fileExists(atPath: file.path) { atual = try Data(contentsOf: file) }
            let sealed: Data
            do { sealed = try IndexCipher.seal(plain, key: key, over: atual) } catch is IndexCipher.StaleKey { throw Sessao.Falha.travada }
            try gravarDuravel(sealed, em: file)
        }
    }

    /// A troca da RK grava os metadados ja cifrados com a chave nova, na mesma vez das gravacoes da sessao.
    static func gravarGirado(_ dados: Data) throws {
        guard let directory, let file else { throw Sessao.Falha.semPasta }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try trava.withLock { try gravarDuravel(dados, em: file) }
    }

    /// Grava e troca de uma vez, e so volta depois de a troca estar no disco: fsync do arquivo novo,
    /// rename e fsync da pasta, como o `gravarAtomico` do Cofre.kt. O `.atomic` do Foundation faz o
    /// rename sem o fsync da pasta, e no f2fs um reinicio forcado logo depois voltava o arquivo antigo:
    /// quem tem o PIN devolvia a conta das passphrases erradas reiniciando o celular (revisao de
    /// seguranca do Android de 26/10/2026).
    static func gravarDuravel(_ dados: Data, em arquivo: URL) throws {
        let temporario = arquivo.path + ".novo"
        let fd = open(temporario, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        var ok = dados.withUnsafeBytes { bruto -> Bool in
            var feito = 0
            while feito < bruto.count {
                let n = write(fd, bruto.baseAddress! + feito, bruto.count - feito)
                if n <= 0 { return false }
                feito += n
            }
            return true
        }
        ok = ok && fsync(fd) == 0
        close(fd)
        guard ok, rename(temporario, arquivo.path) == 0 else {
            unlink(temporario)
            throw CocoaError(.fileWriteUnknown)
        }
        // O arquivo ja foi trocado: daqui em diante, falhar deixaria a memoria diferente do disco. O
        // fsync da pasta e o melhor esforco.
        let pasta = open(arquivo.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC)
        if pasta >= 0 {
            _ = fsync(pasta)
            close(pasta)
        }
    }

    static func deleteFile() {
        if let file { try? FileManager.default.removeItem(at: file) }
    }
}

/// Uma troca tirada sem criar a ordem nova (`RenewDropNotes`): o registro inteiro, o motivo e a hora.
struct TrocaSolta: Codable, Equatable {
    let record: LimitRenewal
    let motivo: String
    let hora: Date
    /// api-kit 23, M4: `RenewOldOrderState` cru (cancelled/open/ended/unknown); ausente nas gravadas antes (unknown).
    var oldState: String? = nil
    /// Build 28, A2 e A3: as duas moedas como a lista de ordens as mostrava na hora da retirada (o token fora da lista tambem),
    /// para "Criar de novo" e para a linha do cartao. Ausentes nas gravadas antes.
    var venda: Asset? = nil
    var compra: Asset? = nil
    /// F2 da auditoria 8 (18/12/2026): o dono desistiu de uma troca presa (a rede sem resposta sobre a tentativa). Uma tentativa
    /// anterior pode ter criado a ordem nova: o cartao fica, com o "Dispensar", e nunca com o "Criar de novo". Ausente nas
    /// gravadas antes.
    var desistidaPresa: Bool? = nil

    /// O id da linha: a antiga da troca, ou (K2, a ordem nas duas que venceu e nao foi refeita) a propria ordem do registro.
    var antiga: String { (record.replacement?.oldOrderID ?? record.orderID).lowercased() }
}
