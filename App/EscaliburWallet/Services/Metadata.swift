import CryptoKit
import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import Foundation

/// Tudo que a carteira sabe e nao e segredo, mas e privacidade: nomes, enderecos,
/// xpubs, contatos, ajustes, cache de saldo, ordens abertas.
///
/// Cifrado com a chave de indice (derivada da RK) num arquivo com
/// `NSFileProtectionComplete` e fora do backup. Quem pega o aparelho bloqueado nao
/// le, e o iCloud nunca recebe.
struct Metadata: Codable, Equatable {
    var version = 1
    var wallets: [WalletMeta] = []
    var selectedWalletID: UUID?
    var settings = Settings()
    var contacts: [Contact] = []
    /// Enderecos para onde esta carteira ja enviou, por rede. Alimenta o aviso de
    /// primeiro envio e a deteccao de endereco parecido (envenenamento).
    var sentTo: [String: [String]] = [:]
    var balanceCache: [UUID: [String: ChainBalance]] = [:]
    var quoteCache: [String: Quote] = [:]
    var cachedAt: Date?
    /// A hora de cada cotacao do `quoteCache`, pela mesma chave (`LastKnownQuotes`, pedido do dono, 15/12/2026): a cotacao
    /// que a ultima resposta nao trouxe fica no cache com a hora dela, e passa de um dia sai. Opcional para os metadados
    /// gravados antes deste campo abrirem (a cotacao sem hora leva a do `cachedAt`).
    var quoteDates: [String: Date]?
    /// Transacoes EVM transmitidas e ainda em transito, por carteira, rede e conta
    /// (`NonceQueue`). Opcional para os metadados gravados antes deste campo abrirem.
    var pendingEVM: [String: [PendingEVMTransaction]]?
    /// Os envios fora da EVM transmitidos sem resposta certa da rede (`UnsureSend`, a mesma regra do Android): ate a rede
    /// dizer se sairam, ou o prazo vencer. Opcional para os metadados gravados antes deste campo abrirem.
    var unsureSends: [UnsureSend]?
    /// c-221 (L2): as trocas EVM sem prazo na cadeia que a poda da fila tirou e que ainda podem executar (`StuckSwaps`), por
    /// umas tres horas. Opcional para os metadados gravados antes deste campo abrirem.
    var stuckSwaps: [StuckSwap]?
    /// O ultimo aceite da tela de seguranca e responsabilidade (`ResponsibilityView`):
    /// quando e em qual versao do texto. Opcionais para os metadados gravados antes
    /// destes campos abrirem.
    var responsibilityAccepted: Date?
    var responsibilityVersion: Int?
    /// Moedas custom: tokens que o dono adicionou colando o contrato, lidos na rede
    /// antes de salvar (`TokenInspector`). Valem para todas as carteiras que tem a rede.
    /// Opcional para os metadados gravados antes deste campo abrirem.
    var customAssets: [Asset]?

    var customTokens: [Asset] { customAssets ?? [] }
    /// Tokens fora da lista que o CoinGecko lista com o contrato exato
    /// (`TokenRecognitionRules`), por `Asset.id`. Opcional para os metadados antigos.
    var recognizedTokens: [String: TokenIdentity]?
    /// Quando cada token fora da lista foi conferido e o CoinGecko nao reconheceu: nao
    /// pergunta de novo antes de 7 dias.
    var unrecognizedChecks: [String: Date]?
    /// Ordens limite que o dono pediu para refazer quando vencerem (`LimitRenewal`).
    /// Opcional para os metadados gravados antes deste campo abrirem.
    var limitRenewals: [LimitRenewal]?
    /// As trocas de ordem tiradas sem a ordem nova (o motivo, de cada uma), gravadas na MESMA gravacao que tira o registro
    /// (`DroppedReplacement`, pedido de 16/12/2026): a lista de ordens mostra ate o dono dispensar. Nil nos metadados de antes.
    var droppedReplacements: [DroppedReplacement]?
    /// O ultimo historico lido de cada carteira (`CachedActivity`), para a Atividade abrir
    /// na hora. Opcional para os metadados gravados antes deste campo abrirem.
    var activityCache: [UUID: [CachedActivity]]?
    /// Quando o historico de cada rede de cada carteira foi lido, e o saldo daquela hora
    /// (`ActivityFetch`): a Atividade so pergunta de novo a rede que pode ter mudado.
    var activityFetched: [UUID: [String: ActivityFetch]]?
    /// O endereco da logo de cada token fora da lista ja achada (`TokenLogoResolver`),
    /// por `Asset.id`: na abertura seguinte ela aparece na hora, sem a fila do CoinGecko.
    var tokenLogos: [String: URL]?
    /// Tokens fora da lista usados numa ordem ou troca (`TradedAssets`): as ordens abertas
    /// mostram nome, casas e logo deles mesmo depois que saem do saldo.
    var tradedAssets: [Asset]?
    /// Os tokens fora da lista que cada carteira usou numa ordem ou troca (`TradedByWallet`, por `Asset.id`): o que entra no
    /// total de cada uma (revisao de 08/12/2026). Sem teto. Nil nos metadados de antes: a abertura migra, e cada carteira
    /// gravada leva a lista `tradedAssets` de entao (`migrateTradedByWallet`). A da fria fica so na sessao (`persistable`).
    var tradedByWallet: [UUID: Set<String>]?
    /// Pontes entre redes (`BridgeRecord`): a transferencia assinada e o deposito, para
    /// acompanhar ate a entrega conferida no destino. Nada de segredo.
    var bridges: [BridgeRecord]?
    /// Ordens limite da CoW assinadas aqui que a CoW disse ter recusado, ou sem resposta certa
    /// (`SignedOrderRecord`): ate vencer ou a cadeia dizer que terminaram, aparecem em Ordens
    /// abertas com o cancelamento na cadeia. Opcional para os metadados gravados antes deste campo.
    var signedOrders: [SignedOrderRecord]?
    /// As gemeas das ordens nas duas (`DualLimitTwin`): o laco entre a da CoW e a da 1inch, o que a rede ja mostrou e o
    /// cancelamento da CoW assinado junto (so cancela aquela ordem). Opcional para os metadados gravados antes deste campo.
    var dualTwins: [DualLimitTwin]?
    /// Cada ordem da 1inch assinada aqui (`OneInchOrderRecord`), so na 1inch ou gemea: a lista e o cancelamento na rede saem
    /// dela sem depender da API da 1inch. Gravada antes de a ordem sair; sai com a faixa fechada na rede ou o prazo passado.
    /// Opcional para os metadados gravados antes deste campo.
    var oneInchOrders: [OneInchOrderRecord]?

    var selectedWallet: WalletMeta? {
        wallets.first { $0.id == selectedWalletID } ?? wallets.first
    }

    /// Os tokens fora da lista que contam no total desta carteira (`WalletTotal`): os que ela usou numa ordem ou troca.
    func tradedIDs(for wallet: UUID) -> Set<String> {
        TradedByWallet.ids(for: wallet, map: tradedByWallet, legacy: (tradedAssets ?? []).map(\.id))
    }

    /// Os metadados de antes do mapa por carteira: cada carteira gravada leva a lista de entao inteira, e nada sai do total de
    /// ninguem. Devolve se mudou (quem chama grava).
    mutating func migrateTradedByWallet() -> Bool {
        let ids = wallets.filter { !$0.isCold }.map(\.id)
        guard let map = TradedByWallet.migrated(tradedByWallet, legacy: (tradedAssets ?? []).map(\.id), wallets: ids) else { return false }
        tradedByWallet = map
        return true
    }

    /// A carteira saiu: a entrada dela no mapa, e da lista os tokens que so ela usou.
    mutating func forgetTraded(of wallet: UUID) {
        let out = TradedByWallet.removing(wallet, map: tradedByWallet, legacy: tradedAssets)
        tradedByWallet = out.map
        tradedAssets = out.legacy
    }
}

struct WalletMeta: Codable, Equatable, Identifiable, Hashable {
    enum Kind: Codable, Equatable, Hashable {
        case phrase(wordCount: Int)
        case watch(chainID: String)
        /// Uma Escalibur Cold pareada por NFC: `device` e a chave estatica X25519 do aparelho, em hex (publica; acha a
        /// credencial de reconexao no Keychain deste iPhone). O app so tem as chaves publicas das contas: nada assina aqui.
        case cold(device: String)
    }

    enum Origin: String, Codable {
        case created, importedPhrase, importedEnvelope, watch, cold
    }

    let id: UUID
    var name: String
    let kind: Kind
    let origin: Origin
    let createdAt: Date
    var accounts: [DerivedAccount]
    /// Os 4 bytes do fingerprint BIP-32 da raiz, para conferir a 25a palavra.
    var fingerprint: String?
    var hasPassphrase: Bool
    /// Copia no papel confirmada (O4) ou carteira importada (a copia ja existe).
    var backupConfirmedAt: Date?
    /// A passphrase digitada de novo pelo dono, de onde a anotou (auditoria 4, C7-02). So
    /// vale para a carteira com passphrase. Opcional para os metadados antigos abrirem.
    var passphraseConfirmedAt: Date?
    /// O "Pedir a passphrase para enviar" de antes (16/10/2026). Nao vale mais: desde 05/11/2026 a
    /// passphrase nao fica no cofre, e toda assinatura da carteira com passphrase a pede. Fica so
    /// para os metadados antigos abrirem.
    var passphraseToSend: Bool?
    /// A passphrase que uma versao anterior gravou estava fora de NFKD (com acento composto), e a
    /// conta da Cardano dela saiu dos bytes digitados: restaurada pelas palavras, ela muda. E o unico
    /// fato sobre a passphrase que sobra, marcado ao tira-la do cofre (05/11/2026), para o Super
    /// Security continuar recusando essa carteira.
    var legacyCardanoPassphrase: Bool?
    /// A passphrase que uma versao anterior gravou nao dava a raiz da criacao, e saiu do cofre assim mesmo
    /// (05/11/2026): a digitada tambem nao assina nesta versao, e a tela diz isso em vez de contar erro.
    var passphraseUnverified: Bool?
    /// O registro desta carteira com passphrase ja foi conferido sem a passphrase de uma versao anterior (limpo no destravar, ou
    /// sem ela desde sempre): o destravar nao decifra mais a entropia dela so para procurar (auditoria de 06/12/2026). Opcional
    /// para os metadados antigos: sem o campo, ainda nao conferido.
    var passphrasePurged: Bool?
    /// Na importacao, a rede mostrou outra chave no controle da conta da Tron (o golpe da
    /// "frase com saldo"): o Receber da Tron nesta carteira fica fechado. O envio ja recusa
    /// pela leitura das permissoes (`TronSendEngine`). Opcional para os metadados antigos.
    var tronForeignControl: Bool?
    /// Outra chave, conta ou contrato no controle das contas da carteira, por rede (`ForeignControl`; auditoria 8,
    /// 14/11/2026): a delegacao EIP-7702, a RegularKey do XRP Ledger, os assinantes da Stellar, a chave de acesso total da
    /// NEAR, o plugin da TON, o procurador da Polkadot, a chave girada da Aptos. Fora a Tron, que tem a marca propria. O
    /// Receber da rede mostra o aviso, a conta sai de Minhas carteiras e a revisao avisa. Opcional para os metadados antigos.
    var foreignControl: [String: ForeignControl]?
    /// A ultima conferencia de todas as redes (`ForeignControlCheck`): a do destravar espera um dia.
    var foreignControlCheckedAt: Date?
    /// As redes em que a outra chave no controle ja foi lida de verdade (resposta que decidiu, e nao "sem resposta"): a carteira
    /// so conta como sua no envio numa rede lida (rodada 6 da auditoria 8). Opcional para os metadados antigos.
    var foreignControlRead: Set<String>?
    /// Criada aqui com as palavras escolhidas pelo dono: o app sorteia so 7 bits (12 palavras) ou 3 (24), e a frase pode ser a
    /// de outra pessoa, ja delegada; e conferida como a importada (rodada 6 da auditoria 8).
    var chosenWords: Bool?
    /// A versao da carteira TON ja conferida (`TONDiscovery`): a V4R2 sem movimento troca pela W5 da mesma chave que teve.
    /// Uma vez por carteira (auditoria 8, 14/11/2026).
    var tonVersionChecked: Bool?
    var envelopeSealedAt: Date?
    var lastRevealedAt: Date?
    var hiddenAssetIDs: Set<String> = []
    /// Enderecos UTXO ja usados, por rede: indices de recebimento e troco.
    var utxoUsage: [String: UTXOUsage] = [:]
    /// As redes (`Chain.id`) em que esta carteira mandou uma ordem limite a 1inch por este app (so nela ou nas duas), marcadas
    /// logo antes do envio e nunca tiradas sozinhas: so nelas a lista de ordens pergunta a 1inch (pentest de 29/11/2026). Na
    /// fria, que so existe na sessao, a marca vive so na sessao, com a descoberta (`OpenOrdersBook`). Opcional para os
    /// metadados antigos.
    var oneInchChains: Set<String>?

    /// A lista de ordens pergunta a 1inch por esta conta nesta rede. As ordens dela ja estao assinadas: vale onde o contrato
    /// existe (`deployed`), tambem com o interruptor desligado, para nao esconder uma ordem viva.
    func usesOneInch(on chain: Chain) -> Bool { OneInchProtocol.deployed(chain) && oneInchChains?.contains(chain.id) == true }

    /// Sem chave neste app: a de so observar e a carteira fria (as chaves ficam no aparelho). Toda porta que precisa da
    /// frase, da passphrase, do cofre ou do assinador deste iPhone fica fechada para as duas. Para "esta carteira e do dono e
    /// assina" (enviar, receber, trocar, as conferencias da conta, os enderecos proprios), use `signs`/`isObserveOnly`: a fria
    /// e a mesma carteira da quente, so muda quem assina (regra do dono, 27/11/2026).
    var isWatchOnly: Bool {
        switch kind {
        case .watch, .cold: return true
        case .phrase: return false
        }
    }
    /// Uma Escalibur Cold: so leitura no app, quem assina e o aparelho.
    var isCold: Bool { if case .cold = kind { return true }; return false }
    /// So observa: um endereco de outra pessoa (ou do dono) sem chave em lugar nenhum que o app alcance. A unica que nao envia,
    /// nao troca e cujas contas nao contam como do dono.
    var isObserveOnly: Bool { if case .watch = kind { return true }; return false }
    /// Assina: a chave neste app (frase) ou a Escalibur Cold (o aparelho, por toque). As contas sao do dono.
    var signs: Bool { !isObserveOnly }
    /// A chave estatica do aparelho desta carteira fria (32 bytes).
    var coldDeviceKey: [UInt8]? { if case .cold(let device) = kind { return Hex.decode(device) }; return nil }
    /// Quando a carteira fria foi conectada a este iPhone. Opcional para os metadados antigos.
    var coldConnectedAt: Date?
    /// A versao da Escalibur Cold que o aparelho informou na ultima busca das contas (`escalibur_version`, "0.1.0"). Nos
    /// metadados de antes de 25/11/2026 aqui ficava o numero da base (2.13.1), sem `coldFirmwareBase`.
    var coldFirmware: String?
    /// O numero da base que o aparelho informou na mesma busca (2.13.1). Presente: `coldFirmware` e a versao da Escalibur,
    /// ou `nil` quando o firmware e anterior ao campo.
    var coldFirmwareBase: String?
    /// O quarto numero da versao que o aparelho informou na mesma busca (`build_version`, 3 na 2.13.1.3): decide a tela do
    /// aparelho para onde a foto vai (`ColdPictureScreen`). `nil`: nao informado, ou metadados de antes do campo.
    var coldFirmwareBuild: UInt32?
    /// A carteira fria e a com passphrase do aparelho: a passphrase estava ligada na Escalibur Cold na ultima busca das
    /// contas. So decide a carteira do pedido de assinatura (a 01). A passphrase e digitada so no aparelho: o app nunca a
    /// pede, nunca a guarda e nunca a conhece. Nao e o `hasPassphrase` da carteira quente, que abre as telas da passphrase
    /// no app. Opcional para os metadados antigos (sem o campo: a 00).
    var coldPassphrase: Bool?
    /// A versao do pedido em lote que a Escalibur Cold anunciou na ultima busca das contas (`Features.escalibur_batch`). So
    /// com a versao que o app monta o "Assinar tudo na Cold" vai num toque; sem ela, uma a uma.
    var coldBatchVersion: UInt32?
    /// O lote do XRP Ledger e da Stellar que a Escalibur Cold anunciou (`Features.escalibur_batch_ledgers`, mascara 1 = XRP,
    /// 2 = Stellar). Sem ele, a lista dessas redes assina uma a uma.
    var coldLedgerBatches: UInt32?
    /// As palavras anotadas: copia no papel confirmada, ou carteira importada.
    var wordsConfirmed: Bool { backupConfirmedAt != nil || origin != .created }
    /// Sem passphrase, nao ha o que conferir.
    var passphraseConfirmed: Bool { !hasPassphrase || passphraseConfirmedAt != nil }
    /// A carteira pode receber: as palavras e, se houver, a passphrase conferidas.
    var hasBackup: Bool { wordsConfirmed && passphraseConfirmed }

    func account(_ chain: Chain) -> DerivedAccount? { accounts.first { $0.chainID == chain.id } }

    /// Troca e ordem limite: a carteira com chave neste app, ou a Escalibur Cold nas redes EVM, no XRP Ledger e na Stellar
    /// (o mesmo plano da quente, assinado no aparelho por toque). A de so observar nunca.
    func trades(on chain: Chain) -> Bool {
        guard isCold else { return !isWatchOnly }
        return [.evm, .xrpl, .stellar].contains(chain.family)
    }

    /// A carteira com passphrase, quente ou fria (a fria lida com a passphrase ligada no aparelho): fora dos avisos e dos
    /// arquivos que abrem com o iPhone bloqueado, como a quente.
    var passphraseWallet: Bool { hasPassphrase || coldPassphrase == true }

    /// Fora dos avisos (ordem, recebimento, ponte, widget) e dos arquivos que abrem com o iPhone bloqueado: a carteira com
    /// passphrase, quente ou fria, e toda carteira fria, que so existe na sessao aberta pelo toque (decisao do dono,
    /// 29/11/2026). Nada dela fica para depois de o app travar.
    var silentWallet: Bool { passphraseWallet || isCold }
}

/// O que a sessao da fria acrescentou aos mapas que nao sao de uma carteira so: os enderecos para onde ela enviou e os
/// tokens que ela usou numa ordem. So na memoria; os metadados gravados saem sem eles (`Metadata.persistable`).
struct ColdSessionTrail: Equatable {
    var sentTo: [String: Set<String>] = [:]
    var tradedAssetIDs: Set<String> = []

    var isEmpty: Bool { sentTo.isEmpty && tradedAssetIDs.isEmpty }
}

extension Metadata {
    /// Os metadados como vao para o disco (decisao do dono, 29/11/2026): sem a carteira fria da sessao e sem nada dela. Saem a
    /// carteira, o saldo, o historico, as transacoes em transito, os envios sem resposta, as ordens a refazer, as ordens
    /// assinadas, as pontes, a cotacao e o reconhecimento dos tokens que so ela tem, e o que ela acrescentou aos enderecos de
    /// envio e aos tokens usados (`trail`). `coldIDs`: as frias desta abertura do app que ja sairam da lista (uma leitura que
    /// terminou depois de travar grava pelo id dela). A escolhida fria vira `fallbackSelection`, se ela ainda existir.
    /// Sem fria nenhuma, os metadados saem iguais.
    @MainActor
    func persistable(coldIDs extra: Set<UUID> = [], trail: ColdSessionTrail = ColdSessionTrail(), fallbackSelection: UUID? = nil) -> Metadata {
        let cold = Set(wallets.filter(\.isCold).map(\.id)).union(extra)
        guard !cold.isEmpty || !trail.isEmpty else { return self }
        var out = self
        out.wallets.removeAll { $0.isCold || cold.contains($0.id) }
        if let selected = selectedWalletID, cold.contains(selected) || !out.wallets.contains(where: { $0.id == selected }) {
            out.selectedWalletID = fallbackSelection.flatMap { id in out.wallets.contains { $0.id == id } ? id : nil } ?? out.wallets.first?.id
        }
        out.balanceCache = balanceCache.filter { !cold.contains($0.key) }
        out.activityCache = activityCache?.filter { !cold.contains($0.key) }
        out.activityFetched = activityFetched?.filter { !cold.contains($0.key) }
        let prefixes = cold.map { $0.uuidString + "|" }
        out.pendingEVM = pendingEVM?.filter { key, _ in !prefixes.contains { key.hasPrefix($0) } }
        out.unsureSends = unsureSends?.filter { !cold.contains($0.wallet) }
        out.limitRenewals = limitRenewals?.filter { !cold.contains($0.walletID) }
        out.droppedReplacements = droppedReplacements?.filter { !cold.contains($0.record.walletID) }
        out.signedOrders = signedOrders?.filter { !cold.contains($0.walletID) }
        out.dualTwins = dualTwins?.filter { !cold.contains($0.walletID) }
        out.oneInchOrders = oneInchOrders?.filter { !cold.contains($0.walletID) }
        out.bridges = bridges?.filter { !cold.contains($0.walletID) }
        // Os mapas por ativo: so o que nenhuma carteira gravada tem no saldo sai (o token que as duas tem fica).
        func held(_ cache: [UUID: [String: ChainBalance]]) -> (assets: Set<String>, coins: Set<String>) {
            let balances = cache.values.flatMap(\.values)
            // Pentest de 15/12/2026, I1: tambem o levado (`carried`), como em `pruneAssetMaps`: o token da carteira quente nao
            // lido agora nao e "so da fria", e a cotacao e o reconhecimento dele ficam.
            let assets = balances.flatMap { $0.holdings.map(\.asset) + ($0.carried ?? []).map(\.asset) + ($0.unlisted ?? []).map(\.asset) }
            return (Set(assets.map(\.id)), Set(assets.compactMap(\.coingeckoID)))
        }
        let coldHeld = held(balanceCache.filter { cold.contains($0.key) }), kept = held(out.balanceCache)
        let onlyCold = coldHeld.assets.subtracting(kept.assets)
        let onlyColdCoins = coldHeld.coins.subtracting(kept.coins)
        out.recognizedTokens = recognizedTokens?.filter { !onlyCold.contains($0.key) }
        out.unrecognizedChecks = unrecognizedChecks?.filter { !onlyCold.contains($0.key) }
        out.tokenLogos = tokenLogos?.filter { !onlyCold.contains($0.key) }
        let prefix = Portfolio.contractQuotePrefix
        out.quoteCache = quoteCache.filter { key, _ in
            key.hasPrefix(prefix) ? !onlyCold.contains(String(key.dropFirst(prefix.count))) : !onlyColdCoins.contains(key)
        }
        out.quoteDates = quoteDates?.filter { out.quoteCache[$0.key] != nil }
        for (chainID, addresses) in trail.sentTo {
            guard let list = out.sentTo[chainID] else { continue }
            let left = list.filter { !addresses.contains($0) }
            out.sentTo[chainID] = left.isEmpty ? nil : left
        }
        if !trail.tradedAssetIDs.isEmpty {
            out.tradedAssets = tradedAssets?.filter { !trail.tradedAssetIDs.contains($0.id) }
        }
        // O que a fria usou numa ordem fica so na sessao: a entrada dela no mapa nao vai para o disco.
        out.tradedByWallet = tradedByWallet?.filter { !cold.contains($0.key) }
        return out
    }
}


struct Contact: Codable, Equatable, Identifiable, Hashable {
    let id: UUID
    var name: String
    var chainID: String
    var address: String
    var tag: String?
}

struct Settings: Codable, Equatable {
    /// A moeda em que os precos sao buscados ("brl", "usd", "eur"). Segue a unidade
    /// escolhida em Ativos (`choose`), a unica escolha de moeda do app desde 12/10/2026;
    /// com o bitcoin escolhido, o dolar. Quem instala comeca na moeda da regiao do aparelho.
    var currency: String = Settings.regionCurrency

    /// Real no Brasil, euro na zona do euro, dolar no resto do mundo.
    static var regionCurrency: String {
        switch Locale.current.currency?.identifier {
        case "BRL": return "brl"
        case "EUR": return "eur"
        default: return "usd"
        }
    }
    /// Unidade escolhida em Ativos (`Fmt.DisplayUnit`). Nil: a moeda do app.
    var totalUnit: String?

    /// A unidade escolhida em Ativos.
    var displayUnit: Fmt.DisplayUnit {
        totalUnit.flatMap(Fmt.DisplayUnit.init(rawValue:)) ?? Fmt.DisplayUnit(Fmt.Currency(rawValue: currency.uppercased()) ?? .brl)
    }

    /// Escolhe a unidade em Ativos, e com ela a moeda de todos os precos do app.
    /// Devolve se a moeda dos precos mudou (os precos guardados sao da antiga).
    @discardableResult
    mutating func choose(_ unit: Fmt.DisplayUnit) -> Bool {
        totalUnit = unit.rawValue
        let fetch = unit.fiat.coingeckoID
        guard currency != fetch else { return false }
        currency = fetch
        return true
    }

    /// A moeda dos alertas de preco: a escolhida em Ativos (real, dolar ou euro). Com o
    /// bitcoin escolhido, o dolar: um alerta "BTC passou de 1 BTC" nao diz nada.
    var alertCurrency: String {
        switch totalUnit.flatMap(Fmt.DisplayUnit.init(rawValue:)) {
        case .brl?: return "brl"
        case .usd?: return "usd"
        case .eur?: return "eur"
        case .btc?: return "usd"
        case nil: return ["brl", "usd", "eur"].contains(currency) ? currency : "usd"
        }
    }
    /// Moedas marcadas com coracao (ids do CoinGecko), fixadas no topo do Mercado.
    var favoriteCoins: [String]?
    var hideBalances = false
    var biometryEnabled = false
    var autoLockSeconds: Int = 60
    var voice = VoiceSettings()
    /// Passphrases erradas, somadas entre todas as portas que conferem uma (enviar, ver,
    /// criptografar, desligar o pedido, conferir a copia, criar a carteira), e a espera
    /// depois delas (revisao de seguranca de 16/10/2026). Opcional para os metadados antigos.
    var passphraseGuard: PassphraseGuard?
    /// A conta de passphrases erradas de cada carteira, pelo id (revisao de seguranca de
    /// 24/10/2026): acertar a passphrase de uma carteira zera so a dela. A conta unica de antes
    /// (`passphraseGuard`) passa para cada carteira na primeira vez que a conta e tocada.
    var passphraseGuards: [String: PassphraseGuard]?
    var disabledChainIDs: Set<String> = []
    var mevProtection = true
    /// O teclado proprio para as palavras (`WordKeyboardView`). Nil: desligado, o padrao;
    /// opcional para os metadados gravados antes deste campo continuarem abrindo. No modo
    /// reforcado ele vale ligado, qualquer que seja este valor.
    var ownKeyboard: Bool?
    /// Conferir o endereco em todo envio (pedido do dono, 23/10/2026): todo envio pede os 6
    /// ultimos caracteres do destino, lidos na fonte, antes de seguir. Nil: desligado, o padrao;
    /// no Super Security vale ligado, qualquer que seja este valor. Desligar pede o PIN.
    var confirmEveryAddress: Bool?
    /// Envios que a rede aceitou, e se o pedido de nota do app ja apareceu: depois do
    /// segundo envio, a Apple pergunta a nota uma vez (pedido do dono, 16/10/2026).
    var completedSends: Int?
    var reviewAsked: Bool?
    var voicePhraseHash: String?
    var voicePhraseSalt: String?
    /// "Todas as carteiras" ligado (`AppSession.allWalletsMode`, 17/12/2026). Nil: desligado; opcional para os metadados
    /// gravados antes deste campo abrirem.
    var allWallets: Bool?
}

struct VoiceSettings: Codable, Equatable {
    var enabled = false
    var onReveal = true
    var onEnvelope = true
    var onSendAboveFiat: Double? = 5000
    /// Desafios de voz falhos em seguida (tres tentativas cada). Opcional para os
    /// metadados gravados antes deste campo continuarem abrindo. Antigo: a conta agora e
    /// por tentativa (`failedAttempts`).
    var failedChallenges: Int?
    /// Frases erradas seguidas, somadas entre desafios, gravadas antes de cada conferencia:
    /// fechar a folha nao zera (desenho de voz de 14/10/2026, Q1 e Q2).
    var failedAttempts: Int?
    /// Depois de tres desafios falhos, as acoes com voz esperam ate aqui. So para
    /// mostrar a hora; quem decide e o prazo monotono abaixo.
    var lockedUntil: Date?
    /// A pausa no relogio monotono: prazo em segundos desde o boot, e o boot em hex.
    /// Adiantar o relogio do iPhone nao encurta a espera (auditoria 2, B3).
    var lockUptimeDeadline: TimeInterval?
    var lockBoot: String?
    /// A lingua em que a frase e dita e ouvida. Nil: portugues (o padrao antes de
    /// existir a escolha).
    var language: VoiceLanguage?
    /// Envios seguidos sem a frase (abaixo do valor) antes de o proximo pedir a frase.
    /// Nil: sem limite.
    var maxSendsWithoutVoice: Int?
    /// Quantos envios sairam sem a frase desde a ultima frase conferida.
    var sendsWithoutVoice: Int?

    var phraseLanguage: VoiceLanguage { language ?? .portuguese }
    /// A moeda em que o valor do limite foi escolhido ("brl", "usd"). Nil: a moeda
    /// padrao, o real. Se a moeda do app mudar, todo envio pede a frase ate o dono
    /// conferir o valor de novo (auditoria 3, A2: trocar real por dolar multiplicava o
    /// limite por 5).
    var limitCurrency: String?
    /// Envios que sairam sem a frase, para o limite acumulado de 24 h.
    var recentSends: [VoiceSend]?
    /// "Esqueci a frase": o pedido de mexer nos ajustes so com o PIN, valido depois de
    /// 72 h no relogio monotono deste boot.
    var resetUptimeDeadline: TimeInterval?
    var resetBoot: String?
    var resetRequestedAt: Date?

    /// Uma frase dita e conferida conta, certa ou errada; a certa zera depois.
    mutating func countAttempt() { failedAttempts = (failedAttempts ?? 0) + 1 }

    /// Quantas frases ainda cabem antes da pausa.
    func attemptsLeft(limit: Int) -> Int { max(0, limit - (failedAttempts ?? 0)) }

    mutating func startLock(seconds: TimeInterval) {
        lockedUntil = Date.now.addingTimeInterval(seconds)
        lockUptimeDeadline = PINPolicy.uptime + seconds
        lockBoot = Hex.encode(PINPolicy.bootSession)
    }

    mutating func clearResetRequest() {
        resetUptimeDeadline = nil
        resetBoot = nil
        resetRequestedAt = nil
    }

    mutating func clearLock() {
        failedChallenges = nil
        failedAttempts = nil
        lockedUntil = nil
        lockUptimeDeadline = nil
        lockBoot = nil
    }
}

/// Um envio sem a frase de voz: quando (relogio de parede e monotono, com o boot) e
/// quanto, na moeda do limite.
/// A conta de passphrases erradas e a espera, no relogio monotono como a da voz: adiantar a
/// hora do iPhone nao encurta.
struct PassphraseGuard: Codable, Equatable {
    /// Tentativas sem acerto, contadas antes de cada conferencia: fechar o app no meio nao
    /// apaga a tentativa.
    var failures = 0
    /// So para mostrar a hora; quem decide e o prazo monotono.
    var lockedUntil: Date?
    var lockUptimeDeadline: TimeInterval?
    var lockBoot: String?
    /// A ultima tentativa na porta de abrir ou criar com passphrase, que zera depois de um dia
    /// sem tentar (caca de bugs de 25/10/2026, B1). No relogio monotono, com o boot: adiantar a
    /// hora do aparelho nao zera a conta. Opcionais para os metadados gravados antes.
    var lastAttemptAt: Date?
    var lastAttemptUptime: TimeInterval?
    var lastAttemptBoot: String?

    mutating func startLock(seconds: TimeInterval) {
        lockedUntil = Date.now.addingTimeInterval(seconds)
        lockUptimeDeadline = PINPolicy.uptime + seconds
        lockBoot = Hex.encode(PINPolicy.bootSession)
    }

    mutating func clearLock() {
        lockedUntil = nil
        lockUptimeDeadline = nil
        lockBoot = nil
    }

    mutating func markAttempt() {
        lastAttemptAt = Date.now
        lastAttemptUptime = PINPolicy.uptime
        lastAttemptBoot = Hex.encode(PINPolicy.bootSession)
    }

    /// Passou `interval` sem tentar? Medido neste boot; de outro boot nao da para medir, e a
    /// conta segue ate a proxima tentativa recomecar o relogio (falha para o lado de esperar
    /// mais). Sem a identidade do boot, vale o relogio de parede, como na espera.
    func idle(for interval: TimeInterval) -> Bool {
        let boot = PINPolicy.bootSession
        if boot == PINPolicy.unknownBoot { return Date.now.timeIntervalSince(lastAttemptAt ?? Date.now) >= interval }
        guard let uptime = lastAttemptUptime, PINPolicy.isSameBoot(lastAttemptBoot.flatMap(Hex.decode) ?? [], boot) else { return false }
        return PINPolicy.uptime - uptime >= interval
    }
}

struct VoiceSend: Codable, Equatable {
    let at: Date
    let uptime: TimeInterval
    let boot: String
    let fiat: Double
}

/// O arquivo de metadados, cifrado.
enum MetadataStore {
    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Carteira", isDirectory: true)
    }

    static var file: URL { directory.appendingPathComponent("metadados.bin") }

    static func load(key: SymmetricKey) throws -> Metadata {
        guard FileManager.default.fileExists(atPath: file.path) else { return Metadata() }
        let sealed = try Data(contentsOf: file)
        let plain = try IndexCipher.open(sealed, key: key)
        return try JSONDecoder().decode(Metadata.self, from: plain)
    }

    /// Uma gravacao do arquivo por vez: a da sessao, a do destravar e a da troca da RK (`writeRotated`). O conferir e o gravar
    /// ficam juntos sob ela.
    private static let lock = NSLock()

    /// Grava por cima so do arquivo que abre com `key` (revisao de 07/12/2026): a chave de antes de uma troca da RK (uma sessao
    /// que ficou aberta, um destravar que correu junto) recebe `WalletError.locked` e nao grava, em vez de deixar os metadados
    /// ilegiveis quando a troca terminar. `replacing`: so o cadastro do PIN, que comeca os metadados do zero sobre o que sobrou
    /// de um cofre anterior.
    static func save(_ metadata: Metadata, key: SymmetricKey, replacing: Bool = false) throws {
        try prepareDirectory()
        let plain = try JSONEncoder().encode(metadata)
        lock.lock(); defer { lock.unlock() }
        var current: Data?
        if !replacing, FileManager.default.fileExists(atPath: file.path) { current = try Data(contentsOf: file) }
        let sealed: Data
        do { sealed = try IndexCipher.seal(plain, key: key, over: current) } catch is IndexCipher.StaleKey { throw WalletError.locked }
        try writeSealedLocked(sealed)
    }

    /// O arquivo que a troca da RK regravou na chave nova (`KeyServices.root`), sob a mesma trava, fora do backup.
    static func writeRotated(_ sealed: Data) throws {
        try prepareDirectory()
        lock.lock(); defer { lock.unlock() }
        try writeSealedLocked(sealed)
    }

    /// O arquivo gravado e fora do backup: o rename do `writeDurably` troca o arquivo, e a marca e posta de novo em cada um.
    private static func writeSealedLocked(_ sealed: Data) throws {
        try writeDurably(sealed, to: file)
        var url = file
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// Grava e troca de uma vez, e so volta com a troca no disco: F_FULLFSYNC do arquivo novo, rename e
    /// F_FULLFSYNC da pasta. O `.atomic` do Foundation faz o rename sem forcar o disco: e nos metadados
    /// que mora a conta de passphrases erradas de cada carteira, e um desligamento forcado logo depois
    /// de um chute podia devolver a conta e a espera (auditoria iOS de 31/10/2026, AI-02), como no f2fs
    /// do Android (`gravarDuravel`, em `Kit/Sources/Android/EscaliburAndroid/App/Metadados.swift`).
    static func writeDurably(_ data: Data, to destination: URL) throws {
        let temporary = destination.appendingPathExtension("novo")
        // Nasce vazio e ja na classe A; o conteudo vai pelo descritor, e o rename leva a protecao junto.
        try Data().write(to: temporary, options: [.completeFileProtection])
        let handle = try FileHandle(forWritingTo: temporary)
        do {
            try handle.write(contentsOf: data)
            guard fcntl(handle.fileDescriptor, F_FULLFSYNC) == 0 else { throw CocoaError(.fileWriteUnknown) }
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        guard rename(temporary.path, destination.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw CocoaError(.fileWriteUnknown)
        }
        // O arquivo ja foi trocado: daqui em diante, falhar deixaria a memoria diferente do disco. O
        // fsync da pasta e o melhor esforco.
        let folder = open(destination.deletingLastPathComponent().path, O_RDONLY)
        if folder >= 0 {
            if fcntl(folder, F_FULLFSYNC) != 0 { _ = fsync(folder) }
            close(folder)
        }
    }

    static func deleteFile() {
        try? FileManager.default.removeItem(at: file)
    }

    /// O diretorio nasce fora do backup, e isso e conferido, nao presumido.
    private static func prepareDirectory() throws {
        var url = directory
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
}

extension WalletMeta {
    /// A carteira recebe nesta rede: a conta da Tron com outra chave no controle, vista na
    /// importacao, nao recebe por caminho nenhum, nem Receber, nem Copiar endereco, nem ponte
    /// (auditoria de 31/10/2026; C7-05).
    /// Desde 14/11/2026 (auditoria 8, pela regra do dono de sempre a forma mais segura): tambem a conta com outra chave,
    /// conta ou contrato no controle nesta rede (`foreignControl`), como a Tron. Quem instalou a carteira inteligente de
    /// proposito nao recebe por esta rede na Escalibur ate tirar a delegacao; enviar e tirar o saldo seguem, com o aviso.
    func receives(on chain: Chain) -> Bool {
        !(chain.family == .tron && tronForeignControl == true) && foreignControl(on: chain) == nil
    }

    /// Outra chave, conta ou contrato no controle da conta desta rede (fora a Tron, que tem a marca propria). Numa rede EVM,
    /// tambem a marca de outra rede EVM: o endereco e a chave sao os mesmos em todas, e a delegacao 7702 com `chainId` 0 vale
    /// em todas; a marca que o dono nao pos quer dizer frase vazada (rodada 2 da auditoria 8, a forma mais segura).
    func foreignControl(on chain: Chain) -> ForeignControl? {
        if let own = foreignControl?[chain.id] { return own }
        guard chain.family == .evm, let marks = foreignControl else { return nil }
        return Self.evmMarkOrigin(marks).flatMap { marks[$0.id] }
    }

    /// A marca EVM que vale para as outras redes EVM (M1, revisao final de 08/12/2026): a primeira delegacao numa rede em que o
    /// app remove o contrato (`EVMDelegationRevokeEngine.supports`); sem nenhuma, a primeira marca EVM, como antes. Antes valia
    /// sempre a primeira pelo id: o contrato visto numa rede sem remocao fechava todas as EVM e escondia o botao, mesmo com
    /// outra rede marcada onde ele existe.
    static func evmMarkOrigin(_ marks: [String: ForeignControl]) -> Chain? {
        let evm = marks.keys.sorted().compactMap { Chain.find($0) }.filter { $0.family == .evm }
        return evm.first { marks[$0.id]?.kind == .delegation && EVMDelegationRevokeEngine.supports($0) } ?? evm.first
    }

    /// Ja conferida para outra chave no controle, ou criada aqui (nao tem o que ler). A importada que nunca foi conferida (de
    /// antes desta versao, ou o envelope cuja primeira conferencia foi cortada) nao conta como sua no envio: em Minhas carteiras
    /// ela seria o destino da taxa numa conta com varredor (rodada 5 da auditoria 8).
    /// Por rede: a rede sem outra chave para ler conta direto, e a com leitura so depois de lida (rodada 6).
    func controlChecked(on chain: Chain) -> Bool {
        (origin == .created && chosenWords != true) || !ForeignControlCheck.reads(chain) || foreignControlRead?.contains(chain.id) == true
    }

    /// O Receber (e o Copiar endereco, os Enderecos dos Ajustes) mostra o endereco desta rede, quando nao ha marca de outra chave,
    /// que fecha antes (decisao do dono, 29/11/2026, no lugar da de 15/11/2026). A quente mostra ja a rede ja lida; a ainda nao
    /// lida, depois da espera da conferencia da abertura (`waited`, ate 3 s), mesmo sem resposta da rede, com o aviso de que nao
    /// foi conferida: sem internet, o endereco aparece. A rede desligada nos Ajustes nao e consultada, e espera ser ligada. A
    /// fria (o endereco esta no proprio aparelho) so depois da espera e com a rede lida, como antes. A de observacao nao e
    /// conferida.
    func showsReceiveAddress(on chain: Chain, waited: Bool, chainOff: Bool) -> Bool {
        if isObserveOnly { return true }
        if isCold { return waited && controlChecked(on: chain) }
        return controlChecked(on: chain) || (waited && !chainOff)
    }

    /// A rede onde a marca de `foreignControl(on:)` foi vista: a propria, ou, numa EVM, a outra EVM marcada (rodada 3).
    func foreignControlOrigin(on chain: Chain) -> Chain? {
        if foreignControl?[chain.id] != nil { return chain }
        guard chain.family == .evm, let marks = foreignControl else { return nil }
        return Self.evmMarkOrigin(marks)
    }
}
