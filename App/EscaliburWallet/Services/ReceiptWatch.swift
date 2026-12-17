import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation
import UserNotifications

// Aviso de moeda recebida sem servidor: o proprio iPhone confere o saldo das contas de
// tempos em tempos (quando o iOS deixa, a mesma checagem dos alertas de preco) e avisa
// com notificacao local. Nenhuma notificacao remota, nenhum servidor sabendo os enderecos.
//
// O preco disso, dito em Ajustes, Aviso de recebimento, onde ele liga: para conferir com o
// iPhone bloqueado, os enderecos publicos das contas ficam num arquivo proprio, com a protecao
// ate o primeiro desbloqueio (classe C), fora dos metadados cifrados. Nada de chave, frase ou
// nome de carteira. Comeca desligado e so liga pelo dono (auditoria de privacidade,
// 22/10/2026: ligado sozinho, mandava os enderecos de todas as carteiras aos provedores varias
// vezes por dia); desligar apaga o arquivo.
//
// Este arquivo nao toca no cofre, no chaveiro nem nos metadados cifrados, e verificar.sh
// confere: os enderecos chegam de fora, pelo app destravado (`sync`).

/// O que o aviso guarda: as contas a conferir e o ultimo saldo visto de cada ativo.
struct ReceiptWatchFile: Codable, Equatable {
    struct Account: Codable, Equatable, Hashable {
        let chainID: String
        /// Um endereco; nas redes UTXO, os dois ultimos de recebimento usados e o proximo
        /// (`UTXOUsage.receiptIndices`).
        let addresses: [String]
        /// A conta, sem endereco: um resumo da rede e do primeiro endereco dela. E a chave do
        /// saldo visto, que nao muda quando o endereco UTXO de recebimento anda.
        var owner: String? = nil
        /// De uma carteira de so observar, num arquivo de antes de 02/11/2026: nunca entra.
        var watchOnly: Bool? = nil

        var key: String { owner ?? addresses.first ?? "" }
    }

    struct Seen: Codable, Equatable {
        var amount: BigUInt
        let symbol: String
        let decimals: Int
    }

    var enabled = false
    /// Valor e moeda na notificacao. Desligado, a tela bloqueada so diz que entrou moeda.
    /// Comeca desligado (pentest de 14/10/2026, B1): o aviso vem ligado por padrao, e
    /// "Recebeu 10.000 USDT" na tela bloqueada, no relogio ou no Mac marca o dono como alvo.
    var showDetails = false
    var accounts: [Account] = []
    /// "rede|conta|ativo" -> o ultimo saldo visto.
    var seen: [String: Seen] = [:]
    var lastCheck: Date?
    /// Sorteado ao ligar: fixa o provedor de cada endereco UTXO nesta instalacao.
    var salt: UInt64?
    /// Nas redes UTXO, o ultimo valor confirmado de cada endereco ("rede|endereco"): a conferencia
    /// e endereco por endereco (`BalanceService.receiptBalance`).
    var addressSeen: [String: UInt64]?
    /// As contas que entram. As de so observar ficam sempre de fora (pedido do dono, 02/11/2026):
    /// em geral e a carteira fria, e conferi-la junto com as outras ligaria as duas no provedor.
    func admitted(_ all: [Account]) -> [Account] {
        all.filter { $0.watchOnly != true }
    }
}

/// O arquivo do aviso, num diretorio proprio com protecao ate o primeiro desbloqueio
/// (classe C), fora do backup: a checagem roda com o iPhone bloqueado.
enum ReceiptWatchStore {
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Recebimentos", isDirectory: true)
    }

    static var file: URL { directory.appendingPathComponent("recebimentos.json") }

    static func load() -> ReceiptWatchFile {
        guard let data = try? Data(contentsOf: file), let decoded = try? JSONDecoder().decode(ReceiptWatchFile.self, from: data) else {
            return ReceiptWatchFile()
        }
        return decoded
    }

    static func save(_ value: ReceiptWatchFile) throws {
        try prepareDirectory()
        let data = try JSONEncoder().encode(value)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func erase() {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func prepareDirectory() throws {
        let files = FileManager.default
        let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        if files.fileExists(atPath: directory.path) {
            try files.setAttributes(protection, ofItemAtPath: directory.path)
        } else {
            try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: protection)
        }
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
}

/// O que entrou numa conta: o ativo, quanto e em que rede.
struct ReceiptEvent: Equatable {
    let chainID: String
    let symbol: String
    let decimals: Int
    let amount: BigUInt
    /// Para o widget passar a mostrar a moeda que chegou (so ids da lista curada).
    var coingeckoID: String? = nil
    var name: String? = nil
}

/// Quem confere e avisa. Um ator: a checagem do segundo plano, a da abertura e a tela
/// de ajustes nunca gravam o arquivo ao mesmo tempo.
actor ReceiptWatchCenter {
    static let shared = ReceiptWatchCenter()

    nonisolated static let category = "recebimentos"
    /// O atraso maximo de cada rede numa rodada. Pouco: o iOS da cerca de 30 s a checagem
    /// do segundo plano.
    static let maxJitterMilliseconds = 2_500
    /// Com o app aberto, uma checagem a cada 2 minutos no maximo.
    static let foregroundInterval: TimeInterval = 2 * 60
    static let maxPerCheck = 4
    /// O intervalo minimo da conferencia com o app fechado.
    static let backgroundInterval: TimeInterval = 60 * 60

    private var current: ReceiptWatchFile?
    private var checking = false
    /// Auditoria de 17/12/2026, item 5: a primeira leitura pedida (`force`) com outra conferencia no ar espera ela terminar e
    /// roda depois, uma vez so (antes era pulada pelo `checking`). `forcedQueued`: ja ha uma esperando; `waiting`: quem espera.
    private var forcedQueued = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func file() -> ReceiptWatchFile {
        if let current { return current }
        let loaded = ReceiptWatchStore.load()
        current = loaded
        return loaded
    }

    @discardableResult
    func update(_ change: @Sendable (inout ReceiptWatchFile) -> Void) -> ReceiptWatchFile {
        var value = file()
        change(&value)
        current = value
        try? ReceiptWatchStore.save(value)
        BackgroundCheck.reschedule()
        return value
    }

    /// Liga com as contas de agora. A primeira leitura so marca o saldo de partida: ligar
    /// nao avisa do que ja estava na carteira.
    ///
    /// A primeira leitura, a que marca o saldo de partida, segue por baixo e e de quem liga (auditoria de 17/12/2026, M-1): ela
    /// manda os enderecos de todas as carteiras do aviso, e com uma carteira silenciosa aberta fica para a proxima vez (a
    /// primeira leitura que vier so marca a partida, do mesmo jeito). Esperando por ela, o "Ligar o aviso" ficava carregando o
    /// tempo de ler todas as redes (visto pelo dono, 16/10/2026).
    func enable(accounts: [ReceiptWatchFile.Account]) async {
        update { file in
            file.enabled = true
            file.salt = file.salt ?? (try? SecureRandom.uint64())
            file.accounts = file.admitted(accounts)
            file.seen = [:]
            file.addressSeen = [:]
        }
    }

    /// Desliga e apaga: os enderecos nao ficam no aparelho sem uso.
    func disable() {
        current = ReceiptWatchFile()
        ReceiptWatchStore.erase()
        BackgroundCheck.reschedule()
    }

    /// As contas de agora, do app destravado. Conta que saiu leva junto o saldo visto.
    func sync(accounts all: [ReceiptWatchFile.Account]) {
        let accounts = file().admitted(all)
        // Sal que nao saiu (sorteio falhou ao ligar): sorteia de novo agora.
        if file().enabled, file().salt == nil, let salt = try? SecureRandom.uint64() { update { $0.salt = salt } }
        guard file().enabled, file().accounts != accounts else { return }
        update { file in
            file.accounts = accounts
            Self.prune(&file)
        }
    }

    /// O saldo visto so das contas que estao no arquivo: a conferencia que lia a rede quando uma carteira saiu devolvia o visto e
    /// os enderecos UTXO dela, que ficavam ate a proxima mudanca de contas (rodada 17 da auditoria 8).
    private static func prune(_ file: inout ReceiptWatchFile) {
        let keep = Set(file.accounts.map { "\($0.chainID)|\($0.key)" })
        let addresses = Set(file.accounts.flatMap { account in account.addresses.map { "\(account.chainID)|\($0)" } })
        file.seen = file.seen.filter { key, _ in keep.contains(key.split(separator: "|").prefix(2).joined(separator: "|")) }
        file.addressSeen = file.addressSeen?.filter { addresses.contains($0.key) }
    }

    func setShowDetails(_ on: Bool) {
        update { $0.showDetails = on }
    }

    func backgroundRun(now: Date = .now) async {
        guard file().enabled else { return }
        // No maximo uma vez por hora com o app fechado: a cada rodada os provedores recebem os
        // enderecos do IP do momento (auditoria de privacidade, 22/10/2026).
        if let last = file().lastCheck, now.timeIntervalSince(last) < Self.backgroundInterval { return }
        await check(force: true)
    }

    /// Le o saldo de cada conta, compara com o ultimo visto e avisa o que subiu. Token
    /// fora da lista nao conta: e por onde chega o spam.
    func check(force: Bool = false, now: Date = .now) async {
        if checking {
            guard force, !forcedQueued else { return }
            forcedQueued = true
            defer { forcedQueued = false }
            while checking { await withCheckedContinuation { waiting.append($0) } }
            guard !Task.isCancelled else { return }
        }
        let before = file()
        guard before.enabled, !before.accounts.isEmpty else { return }
        if !force, let last = before.lastCheck, now.timeIntervalSince(last) < Self.foregroundInterval { return }
        checking = true
        defer {
            checking = false
            let resumed = waiting
            waiting = []
            for waiter in resumed { waiter.resume() }
        }

        let salt = before.salt ?? 0
        // O arquivo de antes de 02/11/2026 pode ter conta de so observar ate o app abrir: fica de fora.
        let accounts = before.admitted(before.accounts)
        let balances = await withTaskGroup(of: (ReceiptWatchFile.Account, ChainBalance?).self) { group in
            // Em ordem sorteada e cada rede com um atraso proprio: as consultas de todas as
            // redes nao saem juntas, no mesmo segundo, a cada rodada.
            for account in (try? SecureRandom.mixed(accounts)) ?? accounts {
                guard let chain = Chain.all.first(where: { $0.id == account.chainID }), !account.addresses.isEmpty else { continue }
                let (seen, seenAddresses) = Self.seen(for: account, in: before)
                // So o que ja entrou num bloco, e toda mudanca conferida por outro dono: o aviso diz
                // que o saldo ja esta na carteira (pentest de 14/10/2026, M1; revisoes de 23/10/2026).
                group.addTask {
                    try? await Task.sleep(for: .milliseconds((try? SecureRandom.index(below: Self.maxJitterMilliseconds + 1)) ?? 0))
                    // A conferencia com o app na frente cancelada no meio (outra carteira escolhida, o travar; auditoria de
                    // 17/12/2026, M-1): a rede que ainda esperava a vez nao pede nada.
                    guard !Task.isCancelled else { return (account, nil) }
                    return (account, try? await BalanceService.shared.receiptBalance(
                        chain: chain, addresses: account.addresses, salt: salt, seen: seen, seenAddresses: seenAddresses
                    ))
                }
            }
            var out: [(ReceiptWatchFile.Account, ChainBalance)] = []
            for await (account, balance) in group { if let balance { out.append((account, balance)) } }
            return out
        }

        // Cancelada antes de qualquer resposta: nada a gravar, e a proxima conferencia nao espera o intervalo por ela.
        let cut = Task.isCancelled
        if cut, balances.isEmpty { return }
        var value = file()
        guard value.enabled else { return }
        let events = Self.compare(balances, seen: &value.seen)
        for (account, balance) in balances {
            for (address, amount) in balance.perAddress ?? [:] { value.addressSeen = (value.addressSeen ?? [:]).merging(["\(account.chainID)|\(address)": amount]) { $1 } }
        }
        // So o que e das contas que ficaram no arquivo (rodada 17).
        Self.prune(&value)
        // Item 5: so a rodada inteira marca a hora; a cancelada com parte das respostas grava o que viu, e a proxima nao espera
        // o intervalo por ela.
        if !cut { value.lastCheck = now }
        current = value
        try? ReceiptWatchStore.save(value)
        guard !events.isEmpty else { return }
        await Self.post(events, showDetails: value.showDetails)
        // O widget da tela bloqueada mostraria a moeda que entrou, que o aviso discreto
        // esconde: so com o valor e a moeda ligados no aviso (auditoria 4, R7-B3).
        if value.showDetails, let event = events.first(where: { $0.coingeckoID != nil }), let id = event.coingeckoID {
            await WidgetFeed.shared.received(coinID: id, symbol: event.symbol, name: event.name ?? event.symbol)
        }
    }

    /// O saldo visto da conta, por ativo, e o de cada endereco dela.
    static func seen(for account: ReceiptWatchFile.Account, in file: ReceiptWatchFile) -> (assets: [String: BigUInt], addresses: [String: UInt64]) {
        let prefix = "\(account.chainID)|\(account.key)|"
        var assets: [String: BigUInt] = [:]
        for (key, seen) in file.seen where key.hasPrefix(prefix) { assets[String(key.dropFirst(prefix.count))] = seen.amount }
        var addresses: [String: UInt64] = [:]
        for address in account.addresses { if let value = file.addressSeen?["\(account.chainID)|\(address)"] { addresses[address] = value } }
        return (assets, addresses)
    }

    /// O que subiu desde o ultimo saldo visto, atualizando o visto. Ativo visto pela
    /// primeira vez so marca a base; ativo que saiu do saldo (enviado inteiro) volta a
    /// zero, e o proximo que chegar avisa, mesmo menor que o saldo antigo.
    static func compare(_ balances: [(ReceiptWatchFile.Account, ChainBalance)], seen: inout [String: ReceiptWatchFile.Seen]) -> [ReceiptEvent] {
        var events: [ReceiptEvent] = []
        for (account, balance) in balances {
            let prefix = "\(account.chainID)|\(account.key)|"
            // Ativo que nao foi lido nesta rodada nao conta como enviado: zerado aqui, a volta
            // dele avisava o saldo inteiro como recebido (revisao de 23/10/2026).
            let present = Set(balance.holdings.map { "\(prefix)\($0.asset.id)" } + (balance.unread ?? []).map { "\(prefix)\($0)" })
            for key in seen.keys where key.hasPrefix(prefix) && !present.contains(key) { seen[key]?.amount = 0 }
            for holding in balance.holdings {
                let key = "\(prefix)\(holding.asset.id)"
                if let previous = seen[key], holding.amount > previous.amount {
                    events.append(ReceiptEvent(chainID: account.chainID, symbol: holding.asset.symbol, decimals: holding.asset.decimals,
                                               amount: holding.amount - previous.amount,
                                               coingeckoID: holding.asset.coingeckoID, name: holding.asset.name))
                }
                seen[key] = .init(amount: holding.amount, symbol: holding.asset.symbol, decimals: holding.asset.decimals)
            }
        }
        return events
    }

    // MARK: Notificacao

    private static func post(_ events: [ReceiptEvent], showDetails: Bool) async {
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .authorized else { return }
        // Modo calculadora: nenhum aviso sai (a guarda unica, `CalculatorMode`).
        guard await CalculatorMode.notificationsAllowedAnywhere() else { return }
        guard showDetails else {
            let content = content(title: String(localized: "Entrou moeda na carteira"), body: String(localized: "Abra a Escalibur para ver."))
            try? await center.add(UNNotificationRequest(identifier: "recebimento.discreto", content: content, trigger: nil))
            return
        }
        for event in events.prefix(maxPerCheck) {
            let text = ReceiptText.describe(event)
            let id = "recebimento.\(event.chainID).\(event.symbol).\(Int(Date().timeIntervalSince1970))"
            try? await center.add(UNNotificationRequest(identifier: id, content: content(title: text.title, body: text.body), trigger: nil))
        }
        if events.count > maxPerCheck {
            let rest = events.count - maxPerCheck
            try? await center.add(UNNotificationRequest(
                identifier: "recebimento.mais", content: content(title: String(localized: "Mais \(rest) recebimentos"), body: String(localized: "Abra a Atividade para ver.")), trigger: nil
            ))
        }
    }

    private static func content(title: String, body: String) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.categoryIdentifier = category
        content.userInfo = ["recebimento": true]
        return content
    }
}

/// O texto do aviso: o simbolo e o nome da rede vem da lista do app, e o valor sai do
/// saldo lido na rede.
enum ReceiptText {
    static func describe(_ event: ReceiptEvent) -> (title: String, body: String) {
        let chain = Chain.all.first { $0.id == event.chainID }?.name ?? event.chainID
        let symbol = PriceAlertText.safeSymbol(event.symbol)
        let amount = Fmt.crypto(event.amount, decimals: event.decimals, symbol: symbol)
        return (String(localized: "Recebeu \(amount)"), String(localized: "Na \(chain). O saldo novo já está na carteira."))
    }
}

/// A checagem em segundo plano e uma so para os alertas de preco, o aviso de
/// recebimento e as ordens limite abertas: fica na agenda enquanto um deles precisar.
enum BackgroundCheck {
    static func reschedule() {
        let prices = PriceAlertStore.load()
        let receipts = ReceiptWatchStore.load()
        // As gemeas das ordens nas duas tambem: o vigia delas roda nesta checagem, como no Android (`Vigias.precisaDeAgenda`).
        let orders = LimitOrderWatchStore.load()
        if (prices.enabled && !prices.coins.isEmpty) || receipts.enabled || !orders.orders.isEmpty || !(orders.migrated().twinWatch ?? []).isEmpty
            || WidgetSnapshot.read() != nil {
            PriceAlertCenter.schedule()
        } else {
            PriceAlertCenter.cancelSchedule()
        }
    }
}
