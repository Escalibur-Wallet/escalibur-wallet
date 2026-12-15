import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// A busca de Receber no CoinGecko (`CoinCatalog`): so o que o dono digitou, e as redes
/// de uma moeda quando ele toca nela. Guarda as respostas na memoria enquanto o app esta
/// aberto: voltar a uma busca ou a uma moeda nao pergunta de novo.
///
/// A lista embarcada (`CoinList`, catalogo-moedas.json) responde quando o CoinGecko pede
/// pausa: as redes de uma moeda saem dela na hora, e a busca cai nela quando as duas fontes
/// nao respondem (pedido do dono, 30/10/2026: a pausa nunca deve aparecer).
@MainActor
@Observable
final class CoinSearchStore {
    static let shared = CoinSearchStore()

    enum Status: Equatable {
        case loading
        /// As fontes e a lista nao responderam: tentando de novo, sem dizer por que.
        case retrying
        case loaded([CoinSearchResult])
        case failed
        /// Parece o comeco das palavras de uma carteira: a busca nao saiu do iPhone.
        case phrase
        /// Parece uma chave privada: a busca nao saiu do iPhone.
        case privateKey
    }

    private(set) var searches: [String: Status] = [:]
    private(set) var coins: [String: CatalogCoin] = [:]
    private(set) var coinFailures: Set<String> = []
    /// A lista embarcada, lida uma vez, fora da linha principal (2,7 MB).
    private var list: Task<CoinList?, Never>?
    /// Quanto a tela espera a leitura na rede, que traz o aviso do CoinGecko, antes de
    /// mostrar a moeda pela lista.
    static let onlineWait: Duration = .seconds(2)

    /// Espera antes de cada tentativa, em segundos: a primeira na hora. O limite por IP do
    /// CoinGecko sem chave dura por volta de um minuto, e as tentativas cobrem esse tempo.
    static let retryDelays: [Double] = [0, 4, 10, 20, 30]

    /// O cliente da leitura das redes de uma moeda (`CoinCatalog.coinAllNetworks`): o de sempre. So em depuracao,
    /// `-rede-gravada` troca o transporte dele pelas respostas gravadas dos testes de interface (`recordedNetwork`, do modo
    /// demo).
    nonisolated static var coinClient: HTTPClient {
        #if DEBUG
        if let recorded = DebugDemo.recordedNetwork { return recorded }
        #endif
        return .shared
    }

    static func key(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// O texto que pode ser um segredo, com a resposta da lista embarcada: um lugar so, que a proxima busca troca e o travar
    /// apaga. No dicionario, ele ficava ate o app fechar (revisao de seguranca, 09/11/2026).
    private var barred: (key: String, status: Status)?
    /// O numero da ultima busca de cada texto (C5): so ela grava o estado da linha.
    @ObservationIgnored private var generations: [String: Int] = [:]
    private var lockObserver: NSObjectProtocol?

    private init() {
        lockObserver = NotificationCenter.default.addObserver(forName: AppSession.didLock, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.barred = nil }
        }
    }

    /// O segredo nunca entra no dicionario (ficava la, como chave, ate o app fechar): o estado dele e calculado na hora.
    func status(_ query: String) -> Status? {
        if PrivateKeyGuard.looksLikePrivateKey(query) { return .privateKey }
        let key = Self.key(query)
        if Self.looksLikePhrase(key) { return .phrase }
        if CoinCatalog.mayCarrySecret(Self.typed(query)) { return barred?.key == key ? barred?.status : nil }
        return searches[key]
    }

    /// O texto como foi digitado, sem passar para minusculas: a porta do `CoinCatalog` olha as maiusculas.
    static func typed(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Chamada pela tela a cada mudanca do texto, dentro de uma tarefa que o SwiftUI
    /// cancela quando o texto muda de novo: a espera curta antes de perguntar evita uma
    /// chamada por letra.
    func search(_ query: String) async {
        let key = Self.key(query)
        guard key.count >= 2 else { return }
        // A chave privada colada na busca tambem nao vai ao CoinGecko, e nada dela fica guardado (revisao de seguranca,
        // 09/11/2026). O `CoinCatalog.search` tem a porta de novo, para as duas plataformas.
        if Self.looksLikePhrase(key) || PrivateKeyGuard.looksLikePrivateKey(query) { return }
        // O que pode ser um segredo (um pedaco longo, 64 hexadecimais, o comeco de uma chave) nao sai do iPhone e nao entra no
        // dicionario: so a lista embarcada responde.
        if CoinCatalog.mayCarrySecret(Self.typed(query)) {
            barred = (key, .loading)
            // Sem as logos (pentest de 15/12/2026, D8): a linha com imagem baixaria a logo, e o texto que pode ser segredo nao
            // dispara nada na rede, nem pela logo.
            let local = await localSearch(key, images: false)
            if barred?.key == key { barred = (key, .loaded(local)) }
            return
        }
        barred = nil
        if case .loaded? = searches[key] { return }
        // C5 (caca de bugs de 09/12/2026): cada busca tem um numero, por texto. A limpeza de uma busca cancelada (o texto mudou e
        // voltou) so mexe na linha se ainda for a dela: antes, ela apagava o resultado (ou o "carregando") da busca nova com o
        // mesmo texto, e as linhas ficavam brilhando sem tarefa.
        let generation = (generations[key] ?? 0) &+ 1
        generations[key] = generation
        func set(_ status: Status?) { if generations[key] == generation { searches[key] = status } }
        searches[key] = .loading
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else {
            set(nil)
            return
        }
        for (attempt, delay) in Self.retryDelays.enumerated() {
            if attempt > 0 {
                set(.retrying)
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else {
                    set(nil)
                    return
                }
            }
            if let answer = try? await CoinCatalog.search(Self.typed(query)) {
                // As logos da busca do CoinGecko ficam conhecidas pelo id, para a lista de dentro do app usar depois; a resposta
                // do CoinPaprika (`paprika:`, sem o id do CoinGecko) continua sem logo (14/12/2026).
                let found = await MarketService.shared.rememberingImages(answer)
                // Resposta do CoinPaprika (o CoinGecko em pausa) ou nada achado: a lista
                // embarcada primeiro, que tem as moedas pequenas que o CoinPaprika nao tem.
                let reserve = found.isEmpty || found.contains { $0.id.hasPrefix(CoinCatalog.paprikaPrefix) }
                let local = reserve ? await localSearch(key) : []
                guard !local.isEmpty else {
                    set(.loaded(found))
                    return
                }
                let extra = found.filter { result in !local.contains { $0.symbol == result.symbol && $0.name == result.name } }
                set(.loaded(local + extra))
                return
            }
            guard !Task.isCancelled else {
                set(nil)
                return
            }
            // As duas fontes fora: a lista embarcada, com as mesmas conferencias (a logo so a que o app ja conhece pelo id).
            let local = await localSearch(key)
            if !local.isEmpty {
                set(.loaded(local))
                return
            }
        }
        set(.failed)
    }

    /// A moeda na lista embarcada, sem perguntar nada: a busca da troca a compara com a leitura de agora (`TradeCatalog`).
    func localCoin(_ id: String) async -> CatalogCoin? {
        await coinList()?.coin(id: id)
    }

    /// A busca na lista embarcada, fora da linha principal (sao 22 mil moedas). A lista nao traz logo: a moeda com o id do
    /// CoinGecko recebe a que o app ja conhece por ele (a da lista do Mercado ou de uma busca do CoinGecko, so dos hosts de
    /// imagem dele; `MarketService.rememberingImages`), e as outras ficam com as letras (pedido do dono, 14/12/2026). Nada sai
    /// do iPhone por isso.
    /// `images` false: a busca barrada (o texto pode ser segredo) volta sem as logos, so com as letras.
    private func localSearch(_ key: String, images: Bool = true) async -> [CoinSearchResult] {
        guard let list = await coinList() else { return [] }
        let found = await Task.detached(priority: .userInitiated) { list.search(key) }.value
        guard images else { return found }
        return await MarketService.shared.rememberingImages(found)
    }

    /// A lista embarcada, ou nil se o arquivo faltar ou nao abrir.
    private func coinList() async -> CoinList? {
        if list == nil {
            list = Task { await EmbeddedCatalog.load() }
        }
        return await list?.value
    }

    func retry(_ query: String) { searches[Self.key(query)] = nil }

    /// Tres palavras ou mais das listas BIP-39: quem digita (ou cola) a frase aqui, por engano
    /// ou levado por um golpe, mandaria ao CoinGecko o bastante para o resto cair numa GPU
    /// (auditoria 6, A6-11). Nome de moeda quase nunca tem tres palavras da lista.
    static func looksLikePhrase(_ key: String) -> Bool {
        let words = key.split { !$0.isLetter }
        guard words.count >= 3 else { return false }
        let lists = BIP39Language.allCases.compactMap { try? WordlistStore.shared.wordlist(for: $0) }
        return words.filter { word in lists.contains { $0.contains(String(word)) } }.count >= 3
    }

    /// As redes de uma moeda, lidas uma vez por abertura do app.
    /// `symbol` e `name` acham a mesma moeda no CoinPaprika, para juntar as redes das duas
    /// fontes (`CoinCatalog.coinAllNetworks`).
    func coin(_ id: String, symbol: String? = nil, name: String? = nil) async {
        guard coins[id] == nil else { return }
        coinFailures.remove(id)
        if let local = await coinList()?.coin(id: id) {
            await coin(id, local: local, symbol: symbol, name: name)
            return
        }
        for (attempt, delay) in Self.retryDelays.enumerated() {
            if attempt > 0 {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
            }
            if let coin = try? await CoinCatalog.coinAllNetworks(id: id, symbol: symbol, name: name, client: Self.coinClient) {
                coins[id] = coin
                return
            }
            guard !Task.isCancelled else { return }
        }
        coinFailures.insert(id)
    }

    /// A moeda esta na lista embarcada. A leitura na rede ainda vale (o aviso de golpe e as
    /// redes do CoinPaprika), mas a tela so espera por ela `onlineWait`: com o CoinGecko em
    /// pausa, a moeda aparece pela lista. Se a leitura chegar depois, so o aviso entra, para a
    /// tela nao trocar de rede debaixo do dedo.
    private func coin(_ id: String, local: CatalogCoin, symbol: String?, name: String?) async {
        let online = Task { try? await CoinCatalog.coinAllNetworks(id: id, symbol: symbol, name: name, client: Self.coinClient) }
        enum First { case online(CatalogCoin?), late }
        let first = await withTaskGroup(of: First.self) { group -> First in
            group.addTask { .online(await online.value) }
            group.addTask {
                try? await Task.sleep(for: CoinSearchStore.onlineWait)
                return .late
            }
            let first = await group.next() ?? .late
            group.cancelAll()
            return first
        }
        switch first {
        case .online(let fresh?):
            coins[id] = local.merged(with: fresh, addingNetworks: true)
        case .online(nil):
            coins[id] = local
        case .late:
            coins[id] = local
            if let fresh = await online.value, fresh.hasNotice, let shown = coins[id] {
                coins[id] = shown.merged(with: fresh, addingNetworks: false)
            }
        }
    }
}

/// A lista embarcada (catalogo-moedas.json), lida uma vez e dividida entre a busca e a carteira. A carteira so mostra a
/// logo embarcada de um token reconhecido quando esta lista confirma o contrato dele (`CoinList.confirms`).
/// A leitura (2,7 MB, 22 mil moedas) roda fora da linha principal; antes de ela acabar, `loaded` e nil e a logo de fora da
/// lista fica nas letras (revisao de seguranca, 23/11/2026: o `static let` travava a tela na primeira abertura).
@MainActor
enum EmbeddedCatalog {
    private(set) static var loaded: CoinList?
    private static var loading: Task<CoinList?, Never>?

    static func load() async -> CoinList? {
        if let loaded { return loaded }
        if loading == nil { loading = Task.detached(priority: .userInitiated) { read() } }
        let list = await loading?.value
        loaded = list
        return list
    }

    nonisolated private static func read() -> CoinList? {
        guard let url = Bundle.main.url(forResource: "catalogo-moedas", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? CoinList(data: data)
    }
}
