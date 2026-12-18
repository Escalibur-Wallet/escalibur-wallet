import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import Foundation

// Os avisos sem servidor do Android: os alertas de preco, o aviso de recebimento e os da ordem
// limite (o PriceAlertCenter, o ReceiptWatchCenter e o LimitOrderWatch do iOS). O proprio celular
// confere de tempos em tempos, quando o Android deixa, e o app publica notificacoes locais.
// Nenhuma notificacao remota, nenhum token de push, nenhum servidor da Escalibur.
//
// Os arquivos ficam numa pasta propria, na pasta sem backup do app, fora dos metadados cifrados:
// a checagem do segundo plano roda com o app travado, quando o cofre nao abre. No Android essa
// pasta so abre depois do primeiro desbloqueio do aparelho (a classe C do iOS). Nada de chave,
// frase, saldo ou nome de carteira: as moedas escolhidas, os enderecos publicos e o ultimo saldo
// visto, e os UIDs das ordens abertas.
//
// O nucleo so diz o que aconteceu; o texto da notificacao e montado no app, com os formatos da
// regiao.

/// O que um aviso diz. `id` e a etiqueta da notificacao: um aviso novo com o mesmo id substitui o
/// anterior.
struct Aviso: Encodable {
    let id: String
    /// "precos", "recebimentos", "ordens" ou "pontes": o canal de notificacao do Android.
    let canal: String
    /// precos: passou, caiu, subiu, desceu, discreto, mais. recebimentos: recebeu, discreto,
    /// mais. ordens: executada, vence24h, prazo, edicaoPendente. pontes: chegou.
    let tipo: String
    var moeda: String? = nil
    var nome: String? = nil
    var nivel: Double? = nil
    var preco: Double? = nil
    var variacao: Double? = nil
    var unidade: String? = nil
    var quantia: String? = nil
    var rede: String? = nil
    var quantos: Int? = nil
    var ordem: String? = nil
}

enum Vigias {
    /// A pasta dos arquivos, ao lado da carteira na pasta sem backup do app.
    nonisolated(unsafe) static var pasta: URL?
    static let trava = NSLock()
    /// Avisos que sairam com o app aberto (ordem executada vista na lista, ponte que chegou),
    /// esperando a proxima conferencia para virar notificacao.
    nonisolated(unsafe) private static var fila: [Aviso] = []

    static func arquivo(_ nome: String) -> URL? { pasta?.appendingPathComponent(nome) }

    static func ler<T: Decodable>(_ tipo: T.Type, _ nome: String) -> T? {
        guard let url = arquivo(nome), let dados = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(tipo, from: dados)
    }

    static func gravar<T: Encodable>(_ valor: T, _ nome: String) {
        guard let pasta, let url = arquivo(nome), let dados = try? JSONEncoder().encode(valor) else { return }
        try? FileManager.default.createDirectory(at: pasta, withIntermediateDirectories: true)
        try? dados.write(to: url, options: .atomic)
    }

    static func apagar(_ nome: String) {
        guard let url = arquivo(nome) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    static func enfileirar(_ aviso: Aviso) {
        trava.withLock { fila.append(aviso) }
    }

    /// O aviso de quem leu a rede antes: nao entra se um apagar tudo passou no meio (decima primeira passada).
    static func enfileirar(_ aviso: Aviso, epoca: Int) {
        trava.withLock { if epocaDoApagar == epoca { fila.append(aviso) } }
    }

    /// A epoca de agora, lida antes de ler a rede para acompanhar ou assentar uma ordem.
    static var epocaAgora: Int { trava.withLock { epocaDoApagar } }

    /// A etiqueta sorteada de um aviso (12 bytes em hex), o unico jeito de montar uma: nada da ordem, da rede, do ativo
    /// nem da hora, que um leitor de notificacao cruzaria com a cadeia (oitava e nona passadas de 03/11/2026).
    static func etiquetaSorteada() -> String? {
        guard let sorteio = try? SecureRandom.bytes(12), sorteio.count == 12 else { return nil }
        return Hex.encode(sorteio)
    }

    /// A carteira removida: os avisos de ordem que esperavam a proxima conferencia nao saem (o resumo nao diz de
    /// quem e a ordem, entao saem todos os de ordem; sexta passada da auditoria de 03/11/2026).
    static func tirarDaFila(canal: String) {
        trava.withLock { fila.removeAll { $0.canal == canal } }
    }

    /// A conferencia: os tres vigias e o que ficou na fila. `forcar` ignora o intervalo minimo
    /// (a checagem do segundo plano e a moeda nova na lista).
    /// `semRedeDasOutras`: lido na hora em que cada parte que vai a rede comeca (e nao uma vez antes da rodada). Verdadeiro, o
    /// que diz respeito as outras carteiras (o saldo de cada conta do aviso de recebimento, os UIDs a CoW e o vigia das gemeas)
    /// fica para a proxima checagem: com a carteira com passphrase aberta, nada das outras sai na mesma janela (revisao de
    /// 17/12/2026, M-1). O que nao vai a rede (o fim do prazo e o aviso de 24 horas) roda sempre; os precos so levam os ids
    /// das moedas.
    ///
    /// M3 da auditoria de 17/12/2026: as partes que levam os enderecos e os UIDs das carteiras sem passphrase vao com a licenca
    /// de `IntervaloDaTroca.outrasCarteiras`: a carteira com passphrase escolhida no meio espera elas terminarem (ate 10 s) e
    /// mais 1,5 s, e elas esperam o trafego recente dela. Sem a licenca (a com passphrase abriu durante a espera), nada das
    /// outras sai nesta rodada; o que nao vai a rede roda igual.
    ///
    /// L6 (17/12/2026): a licenca so e pedida quando ha o que ler das outras (o aviso de recebimento ligado, ou ordens, gemeas e
    /// vigias no arquivo), e sai logo depois do recebimento e das ordens: os precos (so os ids das moedas) nao a seguram.
    static func conferir(forcar: Bool, semRedeDasOutras: @escaping @Sendable () -> Bool = { false }) async -> [Aviso] {
        async let precos = AlertasDePreco.conferir(forcar: forcar)
        let arquivoDasOrdens = VigiaDeOrdens.arquivo()
        let temOutras = AvisoDeRecebimento.arquivo().enabled || !arquivoDasOrdens.orders.isEmpty
            || !(arquivoDasOrdens.twins?.isEmpty ?? true) || !(arquivoDasOrdens.twinWatch?.isEmpty ?? true)
        let licenca = temOutras ? await IntervaloDaTroca.shared.licenca(id: IntervaloDaTroca.outrasCarteiras, silenciosa: false,
                                                                        enquanto: { !semRedeDasOutras() }) : nil
        let semLicenca = licenca == nil
        let semRede: @Sendable () -> Bool = { semLicenca || semRedeDasOutras() }
        async let recebidos = AvisoDeRecebimento.conferir(forcar: forcar, parar: semRede)
        async let ordens = VigiaDeOrdens.conferir(semRede: semRede)
        let (r, o) = await (recebidos, ordens)
        IntervaloDaTroca.shared.terminou(licenca)
        let novos = await precos + r + o
        let pendentes = trava.withLock { () -> [Aviso] in
            let saida = fila
            fila = []
            return saida
        }
        return pendentes + novos
    }

    /// Se a checagem do segundo plano precisa ficar na agenda.
    static var precisaDeAgenda: Bool {
        let precos = AlertasDePreco.arquivo()
        let ordens = VigiaDeOrdens.arquivo()
        return (precos.enabled && !precos.coins.isEmpty) || AvisoDeRecebimento.arquivo().enabled || !ordens.orders.isEmpty || !(ordens.notices?.isEmpty ?? true)
            || !(ordens.twins?.isEmpty ?? true) || !(ordens.twinWatch?.isEmpty ?? true)
    }

    /// Sobe a cada apagar tudo: a conferencia que esperava a rede para, sem mandar mais UID a CoW nem avisar (decima
    /// passada da auditoria de 03/11/2026, como no iOS).
    nonisolated(unsafe) static var epocaDoApagar = 0

    /// Apagar tudo (as carteiras sairam do aparelho): nenhum arquivo fica, nem a chave dos avisos.
    static func apagarTudo() {
        trava.withLock {
            fila = []
            epocaDoApagar &+= 1
        }
        AlertasDePreco.apagar()
        AvisoDeRecebimento.desligar()
        VigiaDeOrdens.apagar()
        VigiaDeOrdens.apagarChave()
        Vigias.apagar(VigiaDeOrdens.nomeDoFormato)
    }

    struct Estado: Encodable {
        let agendar: Bool
        let avisos: [Aviso]
    }

    /// O simbolo como aparece num aviso: so letras e algarismos, no maximo 10.
    static func simboloSeguro(_ simbolo: String) -> String {
        let limpo = simbolo.uppercased().unicodeScalars.filter { ("A"..."Z").contains($0) || ("0"..."9").contains($0) }
        let texto = String(String.UnicodeScalarView(limpo).prefix(10))
        return texto.isEmpty ? Textos.t("Moeda") : texto
    }
}

// MARK: Alertas de preco

/// O que os alertas guardam: as moedas escolhidas uma a uma, as regras e o ultimo preco visto.
struct PriceAlertFile: Codable, Equatable {
    var enabled = false
    var roundNumbers = true
    /// Variacao em 24 h que avisa, em %; nil desliga.
    var moveThreshold: Double? = 10
    var currency = "brl"
    /// Moeda e preco na notificacao. Desligado, a tela bloqueada so diz "Alerta de preço".
    var showDetails = true
    var coins: [WatchedCoin] = []
    var memory: [String: PriceAlertMemory] = [:]
    var lastCheck: Date?
    /// O dono ja escolheu (ou o app ja ligou de fabrica): o padrao nao volta a ligar.
    var chosen: Bool?

    /// No maximo 7 moedas, como no iOS.
    static let maxCoins = 7
    static let thresholds: [Double] = [5, 10, 15, 20]

    func watches(_ id: String) -> Bool { coins.contains { $0.id == id } }
}

enum AlertasDePreco {
    static let nome = "alertas.json"
    /// Com o app aberto, uma checagem a cada 10 minutos no maximo.
    static let intervaloAberto: TimeInterval = 10 * 60
    static let maximoPorVez = 4
    nonisolated(unsafe) private static var conferindo = false

    /// Ligar sem moeda nenhuma ja vem com Bitcoin, Ethereum, XRP e Solana: fixas, nao saem do saldo.
    static let padrao = [
        WatchedCoin(id: "bitcoin", symbol: "BTC", name: "Bitcoin"),
        WatchedCoin(id: "ethereum", symbol: "ETH", name: "Ethereum"),
        WatchedCoin(id: "ripple", symbol: "XRP", name: "XRP"),
        WatchedCoin(id: "solana", symbol: "SOL", name: "Solana"),
    ]

    static func arquivo() -> PriceAlertFile {
        Vigias.trava.withLock { Vigias.ler(PriceAlertFile.self, nome) ?? PriceAlertFile() }
    }

    /// Muda e grava. A memoria de moeda que saiu da lista sai junto.
    @discardableResult
    static func mudar(_ mudanca: (inout PriceAlertFile) -> Void) -> PriceAlertFile {
        Vigias.trava.withLock {
            var valor = Vigias.ler(PriceAlertFile.self, nome) ?? PriceAlertFile()
            mudanca(&valor)
            valor.memory = valor.memory.filter { id, _ in valor.watches(id) }
            Vigias.gravar(valor, nome)
            return valor
        }
    }

    static func apagar() {
        Vigias.trava.withLock { Vigias.apagar(nome) }
    }

    /// A moeda dos alertas: a escolhida em Ativos; com bitcoin, dolar.
    static func moedaDoApp(_ settings: Settings) -> String {
        switch settings.totalUnit {
        case "brl": return "brl"
        case "usd", "btc": return "usd"
        case "eur": return "eur"
        default: return ["brl", "usd", "eur"].contains(settings.currency) ? settings.currency : "usd"
        }
    }

    /// A moeda do app mudou: os precos guardados eram de outra moeda e viram base nova.
    static func acompanharMoeda(_ moeda: String) {
        guard arquivo().currency != moeda else { return }
        mudar { arquivo in
            arquivo.currency = moeda
            arquivo.memory = [:]
        }
    }

    /// Le os precos confirmados por duas fontes, aplica as regras e diz o que avisar.
    static func conferir(forcar: Bool, agora: Date = .now) async -> [Aviso] {
        let antes = arquivo()
        guard antes.enabled, !antes.coins.isEmpty else { return [] }
        if !forcar, let ultima = antes.lastCheck, agora.timeIntervalSince(ultima) < intervaloAberto { return [] }
        guard Vigias.trava.withLock({ () -> Bool in
            guard !conferindo else { return false }
            conferindo = true
            return true
        }) else { return [] }
        defer { Vigias.trava.withLock { conferindo = false } }
        let cotacoes = await MarketService.shared.alertQuotes(ids: antes.coins.map(\.id), currency: antes.currency)

        // A tela de ajustes pode ter mudado o arquivo durante a leitura: vale o de agora.
        var eventos: [(WatchedCoin, PriceAlertEvent, Quote)] = []
        let depois = mudar { valor in
            guard valor.enabled, valor.currency == antes.currency else { return }
            for moeda in valor.coins {
                guard let cotacao = cotacoes[moeda.id] else { continue }
                var memoria = valor.memory[moeda.id] ?? PriceAlertMemory()
                let novos = PriceAlertRules.evaluate(
                    price: cotacao.price, change24h: cotacao.change24h, memory: &memoria,
                    roundNumbers: valor.roundNumbers, moveThreshold: valor.moveThreshold, now: agora
                )
                valor.memory[moeda.id] = memoria
                eventos += novos.map { (moeda, $0, cotacao) }
            }
            valor.lastCheck = agora
        }
        guard !eventos.isEmpty, depois.enabled else { return [] }
        guard depois.showDetails else {
            // Discreto: um aviso so, sem moeda e sem valor.
            return [Aviso(id: "precos.discreto", canal: "precos", tipo: "discreto")]
        }
        let mostrados = eventos.count > maximoPorVez ? Array(eventos.prefix(maximoPorVez - 1)) : eventos
        var saida = mostrados.map { moeda, evento, cotacao -> Aviso in
            let (tipo, nivel, variacao): (String, Double?, Double?) = switch evento {
            case .crossedUp(let nivel): ("passou", nivel, cotacao.change24h)
            case .crossedDown(let nivel): ("caiu", nivel, cotacao.change24h)
            case .moved(let variacao): (variacao >= 0 ? "subiu" : "desceu", nil, variacao)
            }
            return Aviso(id: "preco.\(moeda.id)", canal: "precos", tipo: tipo, moeda: moeda.id, nome: nomeDa(moeda), nivel: nivel,
                         preco: cotacao.price, variacao: variacao, unidade: depois.currency)
        }
        if eventos.count > mostrados.count {
            saida.append(Aviso(id: "precos.mais", canal: "precos", tipo: "mais", quantos: eventos.count - mostrados.count))
        }
        return saida
    }

    /// O nome vem da lista compilada do app, nunca do provedor: o texto do provedor seria texto de
    /// quem quiser na tela bloqueada. Fora da lista, so o simbolo, filtrado.
    static func nomeDa(_ moeda: WatchedCoin) -> String {
        if let rede = Chain.all.first(where: { $0.coingeckoID == moeda.id }) { return Asset.native(rede).name }
        if let token = TokenRegistry.tokens.first(where: { $0.coingeckoID == moeda.id }) { return token.name }
        return Vigias.simboloSeguro(moeda.symbol)
    }
}

// MARK: Aviso de recebimento

/// O que o aviso guarda: as contas a conferir e o ultimo saldo visto de cada ativo.
struct ReceiptWatchFile: Codable, Equatable {
    struct Account: Codable, Equatable, Hashable {
        let chainID: String
        /// Um endereco; nas redes UTXO, os dois ultimos de recebimento usados e o proximo
        /// (`UTXOUsage.receiptIndices`).
        let addresses: [String]
        /// A conta, sem endereco: um resumo da rede e do primeiro endereco dela. E a chave do saldo
        /// visto, que nao muda quando o endereco UTXO de recebimento anda.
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
    var showDetails = false
    var accounts: [Account] = []
    /// "rede|conta|ativo" -> o ultimo saldo visto.
    var seen: [String: Seen] = [:]
    var lastCheck: Date?
    var chosen: Bool?
    /// Sorteado ao ligar: fixa o provedor de cada endereco UTXO nesta instalacao.
    var salt: UInt64?
    /// Nas redes UTXO, o ultimo valor confirmado de cada endereco ("rede|endereco"): a conferencia e
    /// endereco por endereco (`BalanceService.receiptBalance`).
    var addressSeen: [String: UInt64]?
    /// As contas que entram. As de so observar ficam sempre de fora (pedido do dono, 02/11/2026): em
    /// geral e a carteira fria, e conferi-la junto com as outras ligaria as duas no provedor.
    func admitted(_ all: [Account]) -> [Account] {
        all.filter { $0.watchOnly != true }
    }
}

enum AvisoDeRecebimento {
    static let nome = "recebimentos.json"
    /// O atraso maximo de cada rede numa rodada: as consultas de todas as redes nao saem juntas.
    static let atrasoMaximo = 2_500
    /// Com o app aberto, uma checagem a cada 2 minutos no maximo.
    static let intervaloAberto: TimeInterval = 2 * 60
    static let maximoPorVez = 4
    nonisolated(unsafe) private static var conferindo = false

    static func arquivo() -> ReceiptWatchFile {
        Vigias.trava.withLock { Vigias.ler(ReceiptWatchFile.self, nome) ?? ReceiptWatchFile() }
    }

    @discardableResult
    static func mudar(_ mudanca: (inout ReceiptWatchFile) -> Void) -> ReceiptWatchFile {
        Vigias.trava.withLock {
            var valor = Vigias.ler(ReceiptWatchFile.self, nome) ?? ReceiptWatchFile()
            mudanca(&valor)
            Vigias.gravar(valor, nome)
            return valor
        }
    }

    /// As contas que o aviso confere: as das carteiras que podem receber, nas redes ligadas, so os
    /// enderecos publicos. As de so observar ficam de fora (pedido do dono, 02/11/2026). A carteira com passphrase fica de fora: o arquivo abre com o app travado,
    /// e com ela nele quem extrai os dados do aparelho acha a carteira que o dono quis esconder. A
    /// que ainda nao tem copia conferida tambem: ela nao recebe.
    static func contas(_ metadata: Metadata) -> [ReceiptWatchFile.Account] {
        let desligadas = metadata.settings.disabledChainIDs
        var saida: [ReceiptWatchFile.Account] = []
        var vistas = Set<String>()
        for carteira in metadata.wallets where !carteira.isWatchOnly && !carteira.hasPassphrase && carteira.hasBackup {
            for conta in carteira.accounts {
                guard let rede = Chain.all.first(where: { $0.id == conta.chainID }), !desligadas.contains(rede.id) else { continue }
                // A conta com outra chave no controle (a da Tron, e a das outras redes desde a auditoria 8) nao recebe por caminho nenhum.
                guard carteira.recebe(on: rede) else { continue }
                let enderecos = enderecosDoAviso(conta, rede: rede, uso: carteira.utxoUsage[rede.id])
                guard vistas.insert("\(rede.id)|\(conta.address)").inserted else { continue }
                saida.append(.init(chainID: rede.id, addresses: enderecos, owner: dono(rede, conta.address)))
            }
        }
        return saida
    }

    /// Nas redes UTXO, so o recebimento: os dois ultimos enderecos usados e o proximo.
    static func enderecosDoAviso(_ conta: DerivedAccount, rede: Chain, uso: UTXOUsage?) -> [String] {
        guard rede.family == .utxo, let xpub = conta.accountXPub else { return [conta.address] }
        let saida = (uso ?? UTXOUsage()).receiptIndices.compactMap { indice -> String? in
            guard let chave = try? xpub.derive([0, UInt32(indice)]) else { return nil }
            return try? Address.from(publicKey: chave.publicKey, chain: rede)
        }
        return saida.isEmpty ? [conta.address] : saida
    }

    /// A conta no arquivo sem o endereco: 8 bytes do SHA-256 da rede e do primeiro endereco.
    static func dono(_ rede: Chain, _ endereco: String) -> String {
        Hex.encode(Array(Hash.sha256(Array("\(rede.id)|\(endereco)".utf8)).prefix(8)))
    }

    /// Liga com as contas de agora. A primeira leitura so marca o saldo de partida: ligar nao
    /// avisa do que ja estava na carteira. O valor e a moeda comecam desligados: a tela bloqueada so
    /// diz que entrou moeda, e o dono liga se quiser (pedido do dono, 02/11/2026).
    static func ligar(contas: [ReceiptWatchFile.Account]) {
        mudar { arquivo in
            arquivo.enabled = true
            arquivo.chosen = true
            arquivo.showDetails = false
            arquivo.salt = arquivo.salt ?? (try? SecureRandom.uint64())
            arquivo.accounts = arquivo.admitted(contas)
            arquivo.seen = [:]
            arquivo.addressSeen = [:]
        }
    }

    /// Desliga e apaga: os enderecos nao ficam no aparelho sem uso. Fica so a escolha.
    static func desligar(escolhido: Bool = false) {
        Vigias.trava.withLock {
            Vigias.apagar(nome)
            if escolhido { Vigias.gravar(ReceiptWatchFile(chosen: true), nome) }
        }
    }

    /// As contas de agora, do app destravado. Conta que saiu leva junto o saldo visto.
    static func acompanhar(contas todas: [ReceiptWatchFile.Account]) {
        // Ler e gravar sob a mesma trava, e so com o arquivo de pe e ligado: um desligar ou um apagar tudo no meio deixava o
        // arquivo recriado com os enderecos dentro (rodada 16 da auditoria 8), como o actor do iPhone.
        Vigias.trava.withLock {
            guard var atual = Vigias.ler(ReceiptWatchFile.self, nome), atual.enabled else { return }
            var mudou = false
            // Sal que nao saiu (sorteio falhou ao ligar): sorteia de novo agora.
            if atual.salt == nil, let sal = try? SecureRandom.uint64() { atual.salt = sal; mudou = true }
            let contas = atual.admitted(todas)
            if atual.accounts != contas {
                atual.accounts = contas
                podar(&atual)
                mudou = true
            }
            if mudou { Vigias.gravar(atual, nome) }
        }
    }

    /// Tira so as contas desta carteira, lido e gravado sob a trava: regravar a lista inteira de uma foto de antes da biometria
    /// perdia a marca ou a troca da TON que outra carteira gravou no meio (rodada 16 da auditoria 8). Pelo dono (o resumo da rede
    /// e do primeiro endereco, sem sal) e pelo endereco.
    static func esquecer(_ carteira: WalletMeta) {
        let donos = Set(carteira.accounts.compactMap { conta in Chain.find(conta.chainID).map { dono($0, conta.address) } })
        let enderecos = Set(carteira.accounts.map(\.address))
        Vigias.trava.withLock {
            guard var atual = Vigias.ler(ReceiptWatchFile.self, nome), atual.enabled else { return }
            let antes = atual.accounts
            atual.accounts.removeAll { donos.contains($0.key) || !enderecos.isDisjoint(with: $0.addresses) }
            guard atual.accounts != antes else { return }
            podar(&atual)
            Vigias.gravar(atual, nome)
        }
    }

    /// O saldo visto so das contas que ficaram.
    private static func podar(_ arquivo: inout ReceiptWatchFile) {
        let manter = Set(arquivo.accounts.map { "\($0.chainID)|\($0.key)" })
        let vivos = Set(arquivo.accounts.flatMap { conta in conta.addresses.map { "\(conta.chainID)|\($0)" } })
        arquivo.seen = arquivo.seen.filter { chave, _ in manter.contains(chave.split(separator: "|").prefix(2).joined(separator: "|")) }
        arquivo.addressSeen = arquivo.addressSeen?.filter { vivos.contains($0.key) }
    }

    /// Le o saldo de cada conta, compara com o ultimo visto e diz o que subiu. Token fora da lista
    /// nao conta: e por onde chega o spam.
    /// `parar`: lido antes de a rodada comecar e de novo antes da consulta de cada conta (M-1 de 17/12/2026): com a carteira com
    /// passphrase aberta, nenhum endereco das outras sai. A conta que ficou de fora nao muda o visto, e a hora da rodada nao anda.
    static func conferir(forcar: Bool, agora: Date = .now, parar: @escaping @Sendable () -> Bool = { false }) async -> [Aviso] {
        let antes = arquivo()
        guard antes.enabled, !antes.accounts.isEmpty else { return [] }
        if !forcar, let ultima = antes.lastCheck, agora.timeIntervalSince(ultima) < intervaloAberto { return [] }
        guard !parar() else { return [] }
        guard Vigias.trava.withLock({ () -> Bool in
            guard !conferindo else { return false }
            conferindo = true
            return true
        }) else { return [] }
        defer { Vigias.trava.withLock { conferindo = false } }

        let sal = antes.salt ?? 0
        // O arquivo de antes de 02/11/2026 pode ter conta de so observar ate o app abrir: fica de fora.
        let contas = antes.admitted(antes.accounts)
        let (saldos, parou) = await withTaskGroup(of: (ReceiptWatchFile.Account, ChainBalance?, Bool).self) { grupo in
            // Em ordem sorteada e cada rede com um atraso proprio: as consultas de todas as redes
            // nao saem juntas, no mesmo segundo, a cada rodada.
            for conta in (try? SecureRandom.mixed(contas)) ?? contas {
                guard let rede = Chain.all.first(where: { $0.id == conta.chainID }), !conta.addresses.isEmpty else { continue }
                let (visto, vistoPorEndereco) = vistos(de: conta, em: antes)
                // So o que ja entrou num bloco, e toda mudanca conferida por outro dono: o aviso diz que
                // o saldo ja esta na carteira.
                grupo.addTask {
                    try? await Task.sleep(nanoseconds: UInt64((try? SecureRandom.index(below: atrasoMaximo + 1)) ?? 0) * 1_000_000)
                    // A carteira com passphrase abriu durante o atraso: esta conta nao vai a rede nesta rodada.
                    guard !parar() else { return (conta, nil, true) }
                    return (conta, try? await BalanceService.shared.receiptBalance(
                        chain: rede, addresses: conta.addresses, salt: sal, seen: visto, seenAddresses: vistoPorEndereco
                    ), false)
                }
            }
            var saida: [(ReceiptWatchFile.Account, ChainBalance)] = []
            var parou = false
            for await (conta, saldo, pulada) in grupo {
                if pulada { parou = true }
                if let saldo { saida.append((conta, saldo)) }
            }
            return (saida, parou)
        }

        var eventos: [ReceiptEvent] = []
        // So com o arquivo de pe e ligado: desligado ou apagado durante a rede, nada e recriado (rodada 16 da auditoria 8).
        let depois = Vigias.trava.withLock { () -> ReceiptWatchFile? in
            guard var valor = Vigias.ler(ReceiptWatchFile.self, nome), valor.enabled else { return nil }
            eventos = comparar(saldos, visto: &valor.seen)
            for (conta, saldo) in saldos {
                for (endereco, quantia) in saldo.perAddress ?? [:] { valor.addressSeen = (valor.addressSeen ?? [:]).merging(["\(conta.chainID)|\(endereco)": quantia]) { $1 } }
            }
            // So o que e das contas que ficaram no arquivo: a carteira removida durante a leitura da rede voltava com o visto e os
            // enderecos UTXO dela (rodada 17 da auditoria 8), como no iOS.
            podar(&valor)
            // A rodada que deixou contas de fora (M-1) nao conta como feita: a proxima, com a passphrase fechada, sai sem esperar.
            if !parou { valor.lastCheck = agora }
            Vigias.gravar(valor, nome)
            return valor
        }
        guard let depois, !eventos.isEmpty, depois.enabled else { return [] }
        guard depois.showDetails else {
            return [Aviso(id: "recebimento.discreto", canal: "recebimentos", tipo: "discreto")]
        }
        // A etiqueta, que todo app com acesso as notificacoes le, e sorteada: rede, ativo e hora nela cruzavam com as
        // transferencias publicas da cadeia e chegavam ao endereco (oitava passada da auditoria de 03/11/2026).
        var saida = eventos.prefix(maximoPorVez).compactMap { evento -> Aviso? in
            let rede = Chain.all.first { $0.id == evento.chainID }?.name ?? evento.chainID
            let simbolo = Vigias.simboloSeguro(evento.symbol)
            guard let sorteio = Vigias.etiquetaSorteada() else { return nil }
            return Aviso(id: "recebimento.\(sorteio)", canal: "recebimentos", tipo: "recebeu",
                         quantia: Fmt.cripto(evento.amount, casas: evento.decimals, simbolo: simbolo), rede: rede)
        }
        if eventos.count > maximoPorVez {
            saida.append(Aviso(id: "recebimento.mais", canal: "recebimentos", tipo: "mais", quantos: eventos.count - maximoPorVez))
        }
        return saida
    }

    struct ReceiptEvent: Equatable {
        let chainID: String
        let symbol: String
        let decimals: Int
        let amount: BigUInt
    }

    /// O saldo visto da conta, por ativo, e o de cada endereco dela.
    static func vistos(de conta: ReceiptWatchFile.Account, em arquivo: ReceiptWatchFile) -> ([String: BigUInt], [String: UInt64]) {
        let prefixo = "\(conta.chainID)|\(conta.key)|"
        var ativos: [String: BigUInt] = [:]
        for (chave, visto) in arquivo.seen where chave.hasPrefix(prefixo) { ativos[String(chave.dropFirst(prefixo.count))] = visto.amount }
        var enderecos: [String: UInt64] = [:]
        for endereco in conta.addresses { if let valor = arquivo.addressSeen?["\(conta.chainID)|\(endereco)"] { enderecos[endereco] = valor } }
        return (ativos, enderecos)
    }

    /// O que subiu desde o ultimo saldo visto, atualizando o visto. Ativo visto pela primeira vez so
    /// marca a base; ativo que saiu do saldo (enviado inteiro) volta a zero, e o proximo que chegar
    /// avisa, mesmo menor que o saldo antigo.
    static func comparar(_ saldos: [(ReceiptWatchFile.Account, ChainBalance)], visto: inout [String: ReceiptWatchFile.Seen]) -> [ReceiptEvent] {
        var eventos: [ReceiptEvent] = []
        for (conta, saldo) in saldos {
            let prefixo = "\(conta.chainID)|\(conta.key)|"
            // Ativo que nao foi lido nesta rodada nao conta como enviado: zerado aqui, a volta dele
            // avisava o saldo inteiro como recebido.
            let presentes = Set(saldo.holdings.map { "\(prefixo)\($0.asset.id)" } + (saldo.unread ?? []).map { "\(prefixo)\($0)" })
            for chave in visto.keys where chave.hasPrefix(prefixo) && !presentes.contains(chave) { visto[chave]?.amount = 0 }
            for posicao in saldo.holdings {
                let chave = "\(prefixo)\(posicao.asset.id)"
                if let anterior = visto[chave], posicao.amount > anterior.amount {
                    eventos.append(ReceiptEvent(chainID: conta.chainID, symbol: posicao.asset.symbol, decimals: posicao.asset.decimals,
                                                amount: posicao.amount - anterior.amount))
                }
                visto[chave] = .init(amount: posicao.amount, symbol: posicao.asset.symbol, decimals: posicao.asset.decimals)
            }
        }
        return eventos
    }
}

// MARK: Ordens limite

/// As ordens abertas da CoW acompanhadas: o UID (que traz o endereco do dono e o prazo, os mesmos
/// dados que a CoW publica), a rede e quando vence.
struct LimitOrderWatchFile: Codable, Equatable {
    struct Order: Codable, Equatable {
        let id: String
        let chainID: String
        let expiresAt: Date
        /// O aviso de 24 horas ja saiu (ou a ordem nasceu perto demais do fim para ele).
        var warned: Bool
    }

    /// O aviso do fim do prazo das ordens que o dono pediu para refazer. So um resumo do UID e a
    /// hora: a carteira com passphrase tambem ganha o aviso, e o arquivo nao diz de quem e a ordem.
    struct Notice: Codable, Equatable {
        let key: String
        let at: Date
    }

    var orders: [Order] = []
    var notices: [Notice]?
    /// O formato de antes (o registro inteiro das gemeas): so lido, para passar ao minimo, e nunca mais gravado.
    var twins: [DualLimitTwin]?
    /// A copia minima das gemeas das ordens nas duas (`DualLimitTwinWatchEntry`), como no iOS: o vigia roda tambem aqui, no
    /// segundo plano, so para avisar, sem assinatura, hash da 1inch, ativos nem carteira (decisao do dono, 07/12/2026: o app
    /// nao cancela nada sozinho).
    var twinWatch: [DualLimitTwinWatchEntry]?

    /// O arquivo de antes no formato minimo, como no iOS.
    func migrado() -> LimitOrderWatchFile {
        guard let twins else { return self }
        var valor = self
        let novas = DualLimitTwinWatchEntry.migrating(twins).filter { nova in !(twinWatch ?? []).contains { $0.id == nova.id } }
        let todas = (twinWatch ?? []) + novas
        valor.twinWatch = todas.isEmpty ? nil : todas
        valor.twins = nil
        return valor
    }
}

enum VigiaDeOrdens {
    static let nome = "ordens.json"
    /// Quanto antes do fim do prazo sai o aviso.
    static let antecedencia: TimeInterval = 24 * 60 * 60
    /// Ordem que vence em menos que isto alem das 24 horas nao ganha o aviso: ele chegaria junto
    /// com a propria ordem.
    static let folga: TimeInterval = 60 * 60
    nonisolated(unsafe) private static var conferindo = false

    /// O arquivo, ja no formato minimo: o de antes (as gemeas inteiras, ou as copias com o cancelamento da CoW assinado) e
    /// gravado assim na primeira leitura, como no iOS: a assinatura nao fica no disco.
    static func arquivo() -> LimitOrderWatchFile {
        Vigias.trava.withLock {
            let lido = Vigias.ler(LimitOrderWatchFile.self, nome) ?? LimitOrderWatchFile()
            let antigo = Vigias.arquivo(nome).flatMap { try? Data(contentsOf: $0) }.map(DualLimitTwinWatchEntry.hasLegacyFields) ?? false
            guard lido.twins != nil || antigo else { return lido }
            let migrado = lido.migrado()
            Vigias.gravar(migrado, nome)
            return migrado
        }
    }

    private static func mudar(_ mudanca: (inout LimitOrderWatchFile) -> Void) {
        Vigias.trava.withLock {
            var valor = (Vigias.ler(LimitOrderWatchFile.self, nome) ?? LimitOrderWatchFile()).migrado()
            mudanca(&valor)
            if valor.orders.isEmpty, valor.notices?.isEmpty ?? true, valor.twinWatch?.isEmpty ?? true { Vigias.apagar(nome) } else { Vigias.gravar(valor, nome) }
        }
    }

    static func apagar() {
        Vigias.trava.withLock { Vigias.apagar(nome) }
    }

    /// Uma ordem nas duas da carteira sem passphrase: a copia do registro das gemeas, para o vigia do segundo plano (como no iOS).
    static func acompanharGemeas(_ gemea: DualLimitTwin, agora: Date = .now, epoca: Int) {
        // O prazo nunca pelo relogio do aparelho (adiantado, deixava de fora do vigia uma ordem viva; pentest final de
        // 07/12/2026): so a que a rede ja mostrou resolvida fica de fora.
        guard !gemea.retired(now: agora, chainTime: nil) else { return }
        let dono = String(String(gemea.cowUID.lowercased().dropFirst(2)).dropFirst(64).prefix(40))
        mudar { arquivo in
            guard Vigias.epocaDoApagar == epoca, !donosEsquecidos.contains(dono) else { return }
            var lista = (arquivo.twinWatch ?? []).filter { $0.id != gemea.id }
            lista.append(DualLimitTwinWatchEntry(gemea))
            arquivo.twinWatch = lista
        }
    }

    /// As gemeas lidas na lista que o vigia do segundo plano ainda nao acompanha (17/12/2026, Play 1016): a copia so era feita
    /// no fim do envio (`acompanharGemeas`), e o app fechado a forca no ultimo passo da ordem nas duas deixava as duas ordens
    /// criadas sem o aviso de que uma executou e a outra ainda vale. So a que pode ter saido do aparelho (`oneInchAttempted`
    /// nao falso) e nao resolvida; a que ja esta no arquivo fica como esta.
    /// A gemea cuja copia ja nasceria avisada (`fillNotified`) fica de fora (revisao de 17/12/2026, i): o `atualizarGemeas` a
    /// tira por isso mesmo, e voltar com ela a cada leitura da lista gravava o arquivo duas vezes por leitura.
    static func acompanharGemeasQueFaltam(_ lidas: [DualLimitTwin], agora: Date = .now, epoca: Int) {
        let candidatas = lidas.filter {
            $0.oneInchAttempted != false && !$0.retired(now: agora, chainTime: nil) && DualLimitTwinWatchEntry($0).fillNotified != true
        }
        guard !candidatas.isEmpty else { return }
        let ja = Set((arquivo().twinWatch ?? []).map(\.id))
        let faltam = candidatas.filter { !ja.contains($0.id) }
        guard !faltam.isEmpty else { return }
        mudar { arquivo in
            guard Vigias.epocaDoApagar == epoca else { return }
            var lista = arquivo.twinWatch ?? []
            for gemea in faltam where !lista.contains(where: { $0.id == gemea.id }) {
                let dono = String(String(gemea.cowUID.lowercased().dropFirst(2)).dropFirst(64).prefix(40))
                guard !donosEsquecidos.contains(dono) else { continue }
                lista.append(DualLimitTwinWatchEntry(gemea))
            }
            arquivo.twinWatch = lista.isEmpty ? nil : lista
        }
    }

    /// O que a lista aberta ou a checagem leram: as ja avisadas e as resolvidas saem, como no iOS. O prazo, so pela hora da
    /// rede que a checagem leu (`horas`, por rede); o relogio do aparelho so tira a copia 30 dias depois do prazo (pentest
    /// final de 07/12/2026).
    static func atualizarGemeas(_ novas: [DualLimitTwin], horas: [String: Date] = [:], agora: Date = .now, epoca: Int) {
        mudar { arquivo in
            guard Vigias.epocaDoApagar == epoca, let antigas = arquivo.twinWatch, !antigas.isEmpty else { return }
            let lista = antigas.compactMap { copia -> DualLimitTwinWatchEntry? in
                let lida = novas.first { $0.id == copia.id }
                return copia.retired(after: lida, now: agora, chainTime: horas[copia.chainID]) ? nil : copia
            }
            arquivo.twinWatch = lista.isEmpty ? nil : lista
        }
    }

    /// Uma ordem da CoW, nova ou vista na lista de abertas: passa a ser acompanhada. Ja
    /// acompanhada, nada muda.
    static func acompanhar(id: String, rede: Chain, venceEm: Date, agora: Date = .now, epoca: Int) {
        guard venceEm > agora, CoWProtocol.supports(rede), id.hasPrefix("0x"), Hex.decode(id)?.count == CoWProtocol.uidLength else { return }
        // Dono de carteira removida nesta sessao: uma leitura que terminou depois da remocao nao volta a acompanhar.
        // Conferido dentro da mesma trava do `esquecer`: conferido antes, a gravacao podia cair depois dele.
        let dono = String(String(id.lowercased().dropFirst(2)).dropFirst(64).prefix(40))
        // E a epoca do apagar tudo, na mesma trava: a ordem lida antes dele nao volta ao arquivo (decima primeira passada).
        mudar { arquivo in
            guard Vigias.epocaDoApagar == epoca, !donosEsquecidos.contains(dono), !arquivo.orders.contains(where: { $0.id == id }) else { return }
            let semAviso = venceEm.timeIntervalSince(agora) - antecedencia < folga
            arquivo.orders.append(.init(id: id, chainID: rede.id, expiresAt: venceEm, warned: semAviso))
        }
    }

    /// O resumo do UID que o aviso do fim do prazo guarda no arquivo: nao volta ao UID nem ao endereco sem a chave. O
    /// UID traz o dono nos bytes 32 a 52 (sexta passada da auditoria de 03/11/2026, como no iOS). A etiqueta da
    /// notificacao nao leva nem este resumo (`avisoDeOrdem`).
    private static func resumo(_ id: String, epoca: Int? = nil) -> String? {
        chave(epoca: epoca).map { Hex.encode(Array(Hash.hmacSHA256(key: $0, data: Array(id.utf8)).prefix(12))) }
    }

    /// O aviso de ordem, o unico jeito de montar um: a etiqueta e sorteada a cada aviso (12 bytes), e nao um resumo da
    /// ordem. O mesmo resumo no "24h" e na "executada" ligava as duas horas da mesma ordem para um leitor de
    /// notificacao, que as cruzava com os eventos publicos da cadeia (setima passada da auditoria de 03/11/2026). Sem
    /// sorteio, nenhum aviso. O toque so diz que e uma ordem.
    private static func avisoDeOrdem(_ etiqueta: String) -> Aviso? {
        // "executada-gemea": a da CoW executou e a gemea na 1inch pode ter executado tambem ou ainda valer; "gemea-1inch": a da
        // 1inch executou e a da CoW
        // ainda vale (como no iOS).
        // "gemea-1inch-encerrada": a faixa da 1inch fechou so com o bit 0 e sem `OrderFilled` achado (executada, ou cancelada
        // fora deste app), e a da CoW ainda vale: o aviso nao afirma que executou (pentest final de 07/12/2026).
        guard let tipo = ["executada": "executada", "24h": "vence24h", "prazo": "prazo", "executada-gemea": "executadaGemea",
                          "gemea-1inch": "gemea1inch", "gemea-1inch-encerrada": "gemea1inchEncerrada"][etiqueta] else { return nil }
        guard let sorteio = Vigias.etiquetaSorteada() else { return nil }
        return Aviso(id: "ordem-limite.\(etiqueta).\(sorteio)", canal: "ordens", tipo: tipo, ordem: tipo == "prazo" ? "" : "1")
    }

    /// O resumo sem chave da versao anterior: so para tirar o que ela marcou.
    private static func resumoAntigo(_ id: String) -> String {
        Hex.encode(Array(Hash.sha256(Array(id.utf8)).prefix(12)))
    }

    /// A chave dos resumos: 32 bytes aleatorios por instalacao, ao lado dos arquivos dos vigias (a pasta sem backup
    /// do app), que somem no apagar tudo. Sem ela, o resumo se desfazia por dicionario: o UID de toda ordem executada
    /// e publico na cadeia (sexta passada da auditoria de 03/11/2026, como no iOS).
    static let nomeDaChave = "avisos.chave"
    private static let travaDaChave = NSLock()
    nonisolated(unsafe) private static var chaveLida: [UInt8]?

    /// `epoca`: a de quem vai gravar. Uma chave nova so nasce nessa epoca: entre a conferencia de quem chama e aqui, um
    /// apagar tudo recriava a chave que ele tinha acabado de tirar (decima terceira passada da auditoria de 03/11/2026).
    private static func chave(epoca: Int? = nil) -> [UInt8]? {
        travaDaChave.withLock {
            if let chaveLida { return chaveLida }
            if let url = Vigias.arquivo(nomeDaChave), let dados = try? Data(contentsOf: url), dados.count == 32 {
                chaveLida = Array(dados)
                return Array(dados)
            }
            if let epoca, Vigias.epocaAgora != epoca { return nil }
            // Sem sorteio, nenhum resumo e nenhum aviso de ordem: uma chave fixa voltaria ao dicionario.
            guard let nova = try? SecureRandom.bytes(32), nova.count == 32 else { return nil }
            if let pasta = Vigias.pasta, let url = Vigias.arquivo(nomeDaChave) {
                try? FileManager.default.createDirectory(at: pasta, withIntermediateDirectories: true)
                try? Data(nova).write(to: url, options: .atomic)
            }
            chaveLida = nova
            return nova
        }
    }

    static func apagarChave() {
        travaDaChave.withLock {
            chaveLida = nil
            Vigias.apagar(nomeDaChave)
        }
    }

    static func marcarFimDoPrazo(_ id: String, em: Date, epoca: Int) {
        // Antes do resumo, que recriaria a chave dos avisos depois de um apagar tudo, e de novo na trava da gravacao
        // (decima segunda passada da auditoria de 03/11/2026).
        // E a carteira removida: o dono no UID, como no `acompanhar` (decima terceira passada).
        let dono = String(String(id.lowercased().dropFirst(2)).dropFirst(64).prefix(40))
        guard Vigias.trava.withLock({ !donosEsquecidos.contains(dono) }) else { return }
        guard Vigias.epocaAgora == epoca, let chave = resumo(id, epoca: epoca) else { return }
        mudar { arquivo in
            guard Vigias.epocaDoApagar == epoca, !donosEsquecidos.contains(dono) else { return }
            var lista = arquivo.notices ?? []
            lista.removeAll { $0.key == chave }
            lista.append(.init(key: chave, at: em))
            arquivo.notices = lista
        }
    }

    /// D (08/12/2026, o `scheduleEditReminder` do iOS): a edicao ou renovacao com a ordem antiga cancelada e a nova ainda nao
    /// criada. Um aviso por troca, sem ativo nem valor, no mesmo canal e no mesmo arquivo dos de fim do prazo; sai na primeira
    /// conferencia do vigia depois de `em` (o fim da espera do cancelamento). Fora a carteira com passphrase (quem chama
    /// confere) e o modo calculadora (a guarda do `publicar`).
    ///
    /// Baixo 4 do fecho de 08/12/2026: a chave e uma por troca, o prefixo mais o resumo com a chave da instalacao da ordem
    /// antiga (o mesmo HMAC dos avisos de fim do prazo: nao revela ativo nem carteira, e nao se desfaz por dicionario). Com a
    /// chave fixa de antes, duas trocas dividiam um aviso so (a segunda remarcava a hora da primeira, e criar a nova de uma
    /// apagava o aviso da outra), e remover a carteira nao o tirava. A etiqueta da notificacao continua sorteada.
    static let prefixoDaEdicao = "edicao-pendente"

    static func chaveDaEdicao(_ antiga: String, epoca: Int? = nil) -> String? {
        resumo(antiga.lowercased(), epoca: epoca).map { prefixoDaEdicao + "." + $0 }
    }

    /// Ja ha um aviso "Falta criar a ordem nova" gravado para esta antiga (de qualquer tela).
    static func temEdicaoPendente(antiga: String) -> Bool {
        guard let chave = chaveDaEdicao(antiga) else { return false }
        return arquivo().notices?.contains { $0.key == chave } == true
    }

    static func marcarEdicaoPendente(antiga: String, em: Date, epoca: Int) {
        guard Vigias.epocaAgora == epoca, let chave = chaveDaEdicao(antiga, epoca: epoca) else { return }
        mudar { arquivo in
            guard Vigias.epocaDoApagar == epoca else { return }
            var lista = arquivo.notices ?? []
            lista.removeAll { $0.key == chave }
            lista.append(.init(key: chave, at: em))
            arquivo.notices = lista
        }
    }

    /// A troca saiu do registro (a nova criada, a desistencia, o cancelamento que falhou, a carteira removida): o aviso dela sai.
    /// A chave fixa de antes deste formato sai junto: ela nao diz de qual troca era.
    static func desmarcarEdicaoPendente(antiga: String) {
        // Sem aviso de edicao guardado, nada a tirar: o resumo recriaria a chave dos avisos (como no `desmarcarFimDoPrazo`).
        guard arquivo().notices?.contains(where: { $0.key.hasPrefix(prefixoDaEdicao) }) == true else { return }
        let chaves = Set([chaveDaEdicao(antiga), prefixoDaEdicao].compactMap { $0 })
        mudar { $0.notices?.removeAll { chaves.contains($0.key) } }
    }

    /// Os avisos de um registro da lista `limitRenewals` (a carteira removida): o de fim do prazo e, no registro de troca em
    /// curso, o de "Falta criar a ordem nova".
    static func desmarcarAvisos(doRegistro orderID: String) {
        desmarcarFimDoPrazo(orderID)
        if orderID.hasPrefix(LimitRenewal.replacementPrefix) {
            desmarcarEdicaoPendente(antiga: String(orderID.dropFirst(LimitRenewal.replacementPrefix.count)))
        }
    }

    /// Uma vez por formato: os avisos de fim do prazo guardados pela versao anterior tinham o resumo sem chave (que se
    /// desfaz por dicionario) e valiam tambem para a carteira com passphrase. Ficam so os das ordens a refazer das
    /// carteiras sem passphrase, com o resumo com chave e a mesma hora (setima passada da auditoria de 03/11/2026).
    static let nomeDoFormato = "avisos.formato-2"

    static func migrarAvisos(renovadas: [String]) {
        guard let url = Vigias.arquivo(nomeDoFormato), !FileManager.default.fileExists(atPath: url.path) else { return }
        var pares: [(antigas: Set<String>, nova: String)] = []
        for id in renovadas {
            guard let nova = resumo(id) else { return }
            pares.append(([nova, resumoAntigo(id)], nova))
        }
        mudar { arquivo in
            guard let lista = arquivo.notices else { return }
            arquivo.notices = lista.compactMap { aviso in
                pares.first { $0.antigas.contains(aviso.key) }.map { LimitOrderWatchFile.Notice(key: $0.nova, at: aviso.at) }
            }
        }
        try? Data().write(to: url, options: .atomic)
    }

    static func desmarcarFimDoPrazo(_ id: String) {
        // Sem aviso guardado, nada a tirar: o resumo recriaria a chave dos avisos (decima segunda passada).
        guard !(arquivo().notices?.isEmpty ?? true) else { return }
        let chaves = Set([resumo(id), resumoAntigo(id)].compactMap { $0 })
        mudar { $0.notices?.removeAll { chaves.contains($0.key) } }
    }

    /// A ordem terminou (ou o dono cancelou): sai do arquivo. Devolve se ainda estava nele.
    @discardableResult
    static func esquecer(_ id: String) -> Bool {
        var estava = false
        mudar { arquivo in
            estava = arquivo.orders.contains { $0.id == id }
            arquivo.orders.removeAll { $0.id == id }
        }
        return estava
    }

    /// A carteira removida: saem as ordens dela, pelo dono no UID (bytes 32 a 52) ou pelo id (o
    /// `forget(owners:ids:)` do iOS, quarta passada da auditoria de 03/11/2026).
    /// Os donos de carteiras removidas nesta sessao: `acompanhar` recusa as ordens deles, como no iOS. So muda dentro
    /// da trava dos vigias (`mudar`), e a carteira que volta a ser adicionada sai dele (sexta passada de 03/11/2026).
    nonisolated(unsafe) private static var donosEsquecidos: Set<String> = []

    static func lembrar(donos: Set<String>) {
        guard !donos.isEmpty else { return }
        mudar { _ in donosEsquecidos.subtract(donos) }
    }

    /// O dono no UID da ordem (bytes 32 a 52), em hex minusculo sem o 0x; vazio se o UID nao tem o tamanho certo.
    private static func dono(daOrdem id: String) -> String {
        let hex = id.lowercased().hasPrefix("0x") ? String(id.lowercased().dropFirst(2)) : id.lowercased()
        return hex.count == 112 ? String(hex.dropFirst(64).prefix(40)) : ""
    }

    static func esquecer(donos: Set<String>, ids: Set<String>) {
        defer { Vigias.tirarDaFila(canal: "ordens") }
        mudar { arquivo in
            donosEsquecidos.formUnion(donos)
            arquivo.orders.removeAll { ordem in
                ids.contains(ordem.id.lowercased()) || donos.contains(dono(daOrdem: ordem.id))
            }
            arquivo.twinWatch?.removeAll { gemea in ids.contains(gemea.cowUID.lowercased()) || donos.contains(dono(daOrdem: gemea.cowUID)) }
        }
    }

    /// A lista de ordens abertas viu a ordem sair com o andamento final. Executada avisa (se ainda
    /// estava acompanhada: o aviso sai uma vez so); o resto so sai do arquivo.
    static func assentar(_ id: String, executada: Bool, umInchAberta: Bool = false, epoca: Int) {
        guard Vigias.epocaAgora == epoca else { return }
        if esquecer(id), executada, let aviso = avisoDeOrdem(umInchAberta ? "executada-gemea" : "executada") { Vigias.enfileirar(aviso, epoca: epoca) }
    }

    /// A lista de ordens abertas viu uma ordem so da 1inch sair com o `OrderFilled` dela achado na rede: o aviso de executada,
    /// uma vez (a lista so chama na leitura em que a ordem sai). So das carteiras sem passphrase (quem chama confere).
    static func avisarExecutada(epoca: Int) {
        guard Vigias.epocaAgora == epoca, let aviso = avisoDeOrdem("executada") else { return }
        Vigias.enfileirar(aviso, epoca: epoca)
    }

    /// O aviso de 24 horas das que estao perto do fim, e a pergunta a CoW pelo andamento de cada
    /// uma. Sem resposta, fica para a proxima vez. Os avisos nao dizem ativo nem valor.
    /// `semRede` (M-1 de 17/12/2026): lido na hora em que cada parte que vai a rede comeca. Verdadeiro, o vigia das gemeas e as
    /// perguntas a CoW ficam para a proxima checagem (e, uma vez pulada uma parte, as seguintes desta rodada tambem: o rotulo
    /// da executada depende do vigia das gemeas); o fim do prazo, o aviso de 24 horas e a vencida que sai do arquivo, nao.
    static func conferir(agora: Date = .now, semRede: @escaping @Sendable () -> Bool = { false }) async -> [Aviso] {
        // A epoca antes do arquivo: aqui roda em threads, e um apagar tudo entre a leitura do arquivo e a da epoca
        // mandava a CoW o UID das ordens lidas antes dele (decima segunda passada da auditoria de 03/11/2026).
        let epoca = Vigias.epocaAgora
        var semRedeNestaRodada = false
        func podeIrARede() -> Bool {
            if !semRedeNestaRodada, semRede() { semRedeNestaRodada = true }
            return !semRedeNestaRodada
        }
        let lido = arquivo()
        let ordens = lido.orders
        guard !ordens.isEmpty || !(lido.notices?.isEmpty ?? true) || !(lido.twinWatch?.isEmpty ?? true), Vigias.trava.withLock({ () -> Bool in
            guard !conferindo else { return false }
            conferindo = true
            return true
        }) else { return [] }
        defer { Vigias.trava.withLock { conferindo = false } }
        // O vigia das gemeas, como no iOS, so para avisar: nada e enviado. As mesmas RPCs e a mesma CoW de sempre; roda onde o
        // contrato da 1inch existe, tambem com o interruptor desligado numa versao futura (as ordens ja estao assinadas). A da
        // 1inch executada com a da CoW aberta vira aviso, uma vez (so as carteiras sem passphrase estao aqui).
        var comDono: [(dono: String, aviso: Aviso)] = []
        var umInchAberta = Set<String>()
        if let gemeas = lido.twinWatch, !gemeas.isEmpty, podeIrARede() {
            let relatorio = await DualLimitTwinWatch.live(gemeas.map(\.twin), now: agora)
            // A gemea na 1inch nao provadamente encerrada (revisao de 07/12/2026, como no iOS).
            umInchAberta = relatorio.oneInchMayLive
            comDono += avisosDasGemeas(relatorio.events, epoca: epoca)
            atualizarGemeas(relatorio.twins, horas: relatorio.chainTimes, agora: agora, epoca: epoca)
        }
        var saida: [Aviso] = []
        // O fim do prazo das que o dono pediu para refazer: nao precisa de rede. So depois da migracao dos avisos (o
        // primeiro destravar depois de atualizar): antes dela, o arquivo ainda tem os da carteira com passphrase
        // (oitava passada da auditoria de 03/11/2026).
        let migrado = Vigias.arquivo(nomeDoFormato).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let venceram = migrado ? (lido.notices ?? []).filter { $0.at <= agora } : []
        if !venceram.isEmpty {
            let chaves = Set(venceram.map(\.key))
            var tiradas = 0
            var edicoes = 0
            mudar { arquivo in
                guard Vigias.epocaDoApagar == epoca else { return }
                // Uma por troca em curso (`chaveDaEdicao`); a chave fixa de antes conta como uma.
                edicoes = arquivo.notices?.filter { $0.key.hasPrefix(prefixoDaEdicao) && chaves.contains($0.key) }.count ?? 0
                let antes = arquivo.notices?.count ?? 0
                arquivo.notices?.removeAll { chaves.contains($0.key) }
                tiradas = antes - (arquivo.notices?.count ?? 0) - edicoes
            }
            // A etiqueta sorteada e a do fim do prazo (o formato fechado do canal); o texto e o da edicao pendente.
            // Bug hunt 14: uma notificacao por conferencia, por mais trocas que venceram juntas (o lote arma uma por antiga).
            if edicoes > 0, let base = avisoDeOrdem("prazo") {
                saida.append(Aviso(id: base.id, canal: base.canal, tipo: "edicaoPendente", ordem: "1"))
            }
            saida += (0..<max(tiradas, 0)).compactMap { _ in avisoDeOrdem("prazo") }
        }
        // Os avisos de ordem levam o dono: a carteira removida durante a pergunta a rede nao avisa no fim.
        let perto = ordens.filter { !$0.warned && $0.expiresAt > agora && $0.expiresAt.timeIntervalSince(agora) <= antecedencia }
        if !perto.isEmpty {
            // So as que ainda estao no arquivo e sem aviso, conferidas na mesma trava em que sao marcadas: a ordem da
            // carteira removida durante a conferencia nao avisa (sexta passada da auditoria de 03/11/2026).
            let ids = Set(perto.map(\.id))
            var marcadas: [String] = []
            mudar { arquivo in
                guard Vigias.epocaDoApagar == epoca else { return }
                for indice in arquivo.orders.indices where ids.contains(arquivo.orders[indice].id) && !arquivo.orders[indice].warned {
                    arquivo.orders[indice].warned = true
                    marcadas.append(arquivo.orders[indice].id)
                }
            }
            comDono += marcadas.compactMap { id in avisoDeOrdem("24h").map { (dono(daOrdem: id), $0) } }
        }
        let cliente = CoWClient()
        for ordem in ordens {
            guard Vigias.trava.withLock({ Vigias.epocaDoApagar }) == epoca else { return [] }
            guard let rede = Chain.all.first(where: { $0.id == ordem.chainID }), let uid = Hex.decode(ordem.id) else {
                esquecer(ordem.id)
                continue
            }
            // Vencida, sai mesmo sem resposta: a ordem que a CoW nunca teve (a recusada) respondia 404
            // para sempre, e o UID, que traz o endereco, ia a ela a cada checagem (auditoria de 03/11/2026).
            if ordem.expiresAt <= agora {
                esquecer(ordem.id)
                continue
            }
            // M-1: a carteira com passphrase abriu: nenhum UID vai a CoW nesta rodada (o resto do laco so tira as vencidas).
            guard podeIrARede() else { continue }
            guard let andamento = try? await cliente.order(uid: uid, chain: rede) else { continue }
            guard Vigias.trava.withLock({ Vigias.epocaDoApagar }) == epoca else { return [] }
            switch andamento.status {
            case .fulfilled:
                // So a que ainda estava acompanhada: removida a carteira durante a pergunta, nao avisa.
                // Com a gemea na 1inch nao provadamente encerrada, o aviso diz que ela pode ter executado tambem ou ainda valer.
                let etiqueta = umInchAberta.contains(ordem.id.lowercased()) ? "executada-gemea" : "executada"
                if esquecer(ordem.id), let aviso = avisoDeOrdem(etiqueta) { comDono.append((dono(daOrdem: ordem.id), aviso)) }
            case .cancelled, .expired:
                esquecer(ordem.id)
            case .open, .presignaturePending, .unknown:
                if andamento.invalidated || TimeInterval(andamento.validTo) <= agora.timeIntervalSince1970 { esquecer(ordem.id) }
            }
        }
        // Um apagar tudo no fim: nenhum aviso das ordens lidas antes dele. E a carteira removida no meio: nenhum aviso de
        // executada dela, conferido na mesma trava em que o remover esquece o dono (revisao da decima terceira passada).
        return Vigias.trava.withLock { () -> [Aviso] in
            guard Vigias.epocaDoApagar == epoca else { return [] }
            return saida + comDono.filter { !donosEsquecidos.contains($0.dono) }.map(\.aviso)
        }
    }

    /// Os avisos do vigia das gemeas, cada um uma vez por gemea (a marca fica na copia minima, na mesma trava), como no iOS.
    private static func avisosDasGemeas(_ eventos: [DualLimitTwinWatch.Event], epoca: Int) -> [(dono: String, aviso: Aviso)] {
        var marcados: [(uid: String, etiqueta: String)] = []
        mudar { arquivo in
            guard Vigias.epocaDoApagar == epoca, var lista = arquivo.twinWatch else { return }
            for evento in eventos {
                switch evento {
                case .oneInchFilled(let uid):
                    guard let indice = lista.firstIndex(where: { $0.id.lowercased() == uid }), lista[indice].fillNotified != true else { continue }
                    lista[indice].fillNotified = true
                    marcados.append((uid, "gemea-1inch"))
                case .oneInchEnded(let uid):
                    // Encerrada na rede sem prova de execucao: um aviso so, com o texto que nao afirma que executou.
                    guard let indice = lista.firstIndex(where: { $0.id.lowercased() == uid }), lista[indice].fillNotified != true else { continue }
                    lista[indice].fillNotified = true
                    marcados.append((uid, "gemea-1inch-encerrada"))
                }
            }
            arquivo.twinWatch = lista
        }
        return marcados.compactMap { marcado in avisoDeOrdem(marcado.etiqueta).map { (dono(daOrdem: marcado.uid), $0) } }
    }
}

// MARK: Pedidos do app

extension Vigias {
    struct EstadoDosAlertas: Encodable {
        let ligado: Bool
        let redondos: Bool
        let variacao: Double?
        let detalhes: Bool
        let moedas: [WatchedCoin]
        let maximo: Int
        let limites: [Double]
        let unidade: String
    }

    struct EstadoDoRecebimento: Encodable {
        let ligado: Bool
        let detalhes: Bool
    }

    static func estadoDosAlertas() -> EstadoDosAlertas {
        let arquivo = AlertasDePreco.arquivo()
        return EstadoDosAlertas(ligado: arquivo.enabled, redondos: arquivo.roundNumbers, variacao: arquivo.moveThreshold, detalhes: arquivo.showDetails,
                                moedas: arquivo.coins, maximo: PriceAlertFile.maxCoins, limites: PriceAlertFile.thresholds, unidade: arquivo.currency)
    }

    static func estadoDoRecebimento() -> EstadoDoRecebimento {
        let arquivo = AvisoDeRecebimento.arquivo()
        return EstadoDoRecebimento(ligado: arquivo.enabled, detalhes: arquivo.showDetails)
    }

    static func chamar(_ metodo: String, _ pedido: JSONValue) throws -> Data {
        switch metodo {
        case "vigias.preparar":
            // A checagem do segundo plano, com o app fechado: so a pasta, sem abrir a sessao. E as chaves de API, como no
            // `iniciar`, antes de qualquer leitura: o `EVMReader.shared` e o `BalanceService.shared` guardam a lista de
            // provedores (com ou sem a Alchemy) na primeira leitura do processo (pentest de 29/11/2026, L1).
            if let segredos = pedido["segredos"]?.stringValue { Segredos.configurar(Data(segredos.utf8)) }
            if pasta == nil, let caminho = pedido["pasta"]?.stringValue { pasta = URL(fileURLWithPath: caminho) }
            return try Nucleo.json(["agendar": precisaDeAgenda && !Calculadora.calaAvisos])
        case "vigias.conferir":
            // Modo calculadora: o segundo plano nao confere nada nem volta a agenda, e nenhum aviso sai (a guarda unica do
            // iOS, `CalculatorMode.notificationsAllowed`). Desligar o modo devolve a agenda.
            if Calculadora.calaAvisos { return try Nucleo.json(Estado(agendar: false, avisos: [])) }
            let forcar = pedido["forcar"]?.boolValue ?? false
            // Revisao de 17/12/2026 (o M1 do iOS, `LimitOrderForegroundCheck`): a checagem das ordens pede a CoW o andamento de
            // cada ordem acompanhada (o UID traz o dono) e roda o vigia das gemeas, de TODAS as carteiras sem passphrase com
            // ordens no arquivo. Com o app na frente e a carteira com passphrase aberta, esses pedidos e a leitura dela sairiam
            // juntos do mesmo IP: a parte das ordens fica para a proxima checagem sem ela aberta. A checagem do segundo plano
            // (app fora da tela, sem leitura de carteira ao mesmo tempo) segue como estava. O Android nao tem carteira fria.
            // Revisao de 17/12/2026, M-1: o aviso de recebimento tambem (os enderecos de todas as carteiras sem passphrase aos
            // provedores de saldo de cada rede), e a marca e lida na hora em que cada parte vai a rede, e nao uma vez antes da
            // rodada: a carteira com passphrase escolhida no meio para o que ainda nao saiu. Sem olhar se o app esta na frente:
            // destravado com ela escolhida, a checagem do fundo tambem cairia na mesma janela das leituras dela.
            let semRedeDasOutras: @Sendable () -> Bool = {
                Sessao.shared.fase == .unlocked && Sessao.shared.metadata.selectedWallet?.hasPassphrase == true
            }
            let avisos = try esperar { await conferir(forcar: forcar, semRedeDasOutras: semRedeDasOutras) }
            // A marca que chegou durante a conferencia (o dono ligou o modo com ela no meio) tambem cala.
            if Calculadora.calaAvisos { return try Nucleo.json(Estado(agendar: false, avisos: [])) }
            return try Nucleo.json(Estado(agendar: precisaDeAgenda, avisos: avisos))
        case "vigias.agenda":
            return try Nucleo.json(["agendar": precisaDeAgenda && !Calculadora.calaAvisos])

        case "alertas.estado":
            return try Nucleo.json(estadoDosAlertas())
        case "alertas.mudar":
            let moedaDoApp = Sessao.shared.fase == .unlocked ? AlertasDePreco.moedaDoApp(Sessao.shared.metadata.settings) : nil
            AlertasDePreco.mudar { arquivo in
                arquivo.chosen = true
                if let ligado = pedido["ligado"]?.boolValue {
                    arquivo.enabled = ligado
                    if ligado {
                        if arquivo.coins.isEmpty { arquivo.coins = AlertasDePreco.padrao }
                        if let moedaDoApp, arquivo.currency != moedaDoApp {
                            arquivo.currency = moedaDoApp
                            arquivo.memory = [:]
                        }
                    }
                }
                if let redondos = pedido["redondos"]?.boolValue { arquivo.roundNumbers = redondos }
                if pedido["semVariacao"]?.boolValue == true { arquivo.moveThreshold = nil }
                if let variacao = pedido["variacao"]?.doubleValue, PriceAlertFile.thresholds.contains(variacao) { arquivo.moveThreshold = variacao }
                if let detalhes = pedido["detalhes"]?.boolValue { arquivo.showDetails = detalhes }
                if let tirar = pedido["tirar"]?.stringValue { arquivo.coins.removeAll { $0.id == tirar } }
                if let novo = pedido["por"], let id = novo["id"]?.stringValue, !arquivo.watches(id), arquivo.coins.count < PriceAlertFile.maxCoins {
                    let imagem = novo["imagem"]?.stringValue.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
                    arquivo.coins.append(WatchedCoin(id: id, symbol: novo["simbolo"]?.stringValue ?? "", name: novo["nome"]?.stringValue ?? "", image: imagem))
                }
            }
            return try Nucleo.json(estadoDosAlertas())
        case "recebimentos.estado":
            return try Nucleo.json(estadoDoRecebimento())
        case "recebimentos.ligar":
            guard Sessao.shared.fase == .unlocked else { throw Nucleo.Falha(erro: "sessao.travada") }
            AvisoDeRecebimento.ligar(contas: AvisoDeRecebimento.contas(Sessao.shared.metadata))
            return try Nucleo.json(estadoDoRecebimento())
        case "recebimentos.desligar":
            AvisoDeRecebimento.desligar(escolhido: true)
            return try Nucleo.json(estadoDoRecebimento())
        case "recebimentos.detalhes":
            let ligado = pedido["ligado"]?.boolValue ?? false
            AvisoDeRecebimento.mudar { $0.showDetails = ligado }
            return try Nucleo.json(estadoDoRecebimento())
        case "vigias.padrao":
            // Os alertas de preco vem ligados de fabrica: na primeira vez que a carteira abre sem o dono
            // ter escolhido, o app pede a permissao e liga. O aviso de recebimento nao: ele so liga em
            // Ajustes, onde o preco dele esta dito (auditoria de privacidade, 22/10/2026).
            let oferecer = Sessao.shared.fase == .unlocked && !Sessao.shared.metadata.wallets.isEmpty
                && AlertasDePreco.arquivo().chosen != true
            return try Nucleo.json(["oferecer": oferecer])
        case "vigias.ligarDeFabrica":
            // Qualquer resposta vale para sempre; sem permissao, fica desligado.
            guard Sessao.shared.fase == .unlocked, !Sessao.shared.metadata.wallets.isEmpty else { return try Nucleo.json(["ok": false]) }
            let permitido = pedido["permitido"]?.boolValue ?? false
            let metadata = Sessao.shared.metadata
            AlertasDePreco.mudar { arquivo in
                guard arquivo.chosen != true else { return }
                arquivo.chosen = true
                guard permitido else { return }
                arquivo.enabled = true
                arquivo.currency = AlertasDePreco.moedaDoApp(metadata.settings)
                if arquivo.coins.isEmpty { arquivo.coins = AlertasDePreco.padrao }
            }
            return try Nucleo.json(["ok": true])
        case "vigias.acompanhar":
            // Com o app destravado: as contas de agora e a moeda escolhida em Ativos.
            guard Sessao.shared.fase == .unlocked else { return try Nucleo.json(["ok": false]) }
            let metadata = Sessao.shared.metadata
            AvisoDeRecebimento.acompanhar(contas: AvisoDeRecebimento.contas(metadata))
            AlertasDePreco.acompanharMoeda(AlertasDePreco.moedaDoApp(metadata.settings))
            return try Nucleo.json(["ok": true])
        default:
            throw Nucleo.Falha(erro: "metodoDesconhecido")
        }
    }
}
