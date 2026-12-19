import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburNetwork
import Foundation

/// O ultimo historico lido de cada carteira, nos metadados cifrados (o CachedActivity do iOS):
/// so o que a rede ja mostra publicamente.
struct CachedActivity: Codable, Equatable {
    let id: String
    let chainID: String
    let direction: String
    let asset: Asset?
    let amount: BigUInt
    let counterparty: String?
    let date: Date
    let status: String
    let statusNote: String?
    let fee: BigUInt?
    let hash: String
    let suspicious: Bool
    let receivedAsset: Asset?
    let receivedAmount: BigUInt?

    static let limit = 300

    init(_ entry: ActivityEntry) {
        id = entry.id
        chainID = entry.chainID
        direction = entry.direction.rawValue
        asset = entry.asset
        amount = entry.amount
        counterparty = entry.counterparty
        date = entry.date
        switch entry.status {
        case .pending(let note): (status, statusNote) = ("pendente", note)
        case .confirmed: (status, statusNote) = ("confirmada", nil)
        case .failed(let note): (status, statusNote) = ("falhou", note)
        }
        fee = entry.fee
        hash = entry.hash
        suspicious = entry.suspicious
        receivedAsset = entry.receivedAsset
        receivedAmount = entry.receivedAmount
    }

    var entry: ActivityEntry? {
        guard let direction = ActivityEntry.Direction(rawValue: direction) else { return nil }
        let state: ActivityEntry.Status
        switch status {
        case "pendente": state = .pending(statusNote)
        case "confirmada": state = .confirmed
        case "falhou": state = .failed(statusNote)
        default: return nil
        }
        return ActivityEntry(
            id: id, chainID: chainID, direction: direction, asset: asset, amount: amount, counterparty: counterparty, date: date,
            status: state, fee: fee, hash: hash, suspicious: suspicious, receivedAsset: receivedAsset, receivedAmount: receivedAmount
        )
    }
}

/// A ultima leitura do historico de uma rede: quando, e o saldo dela naquela hora.
struct ActivityFetch: Codable, Equatable {
    let at: Date
    let balanceMark: String?
    let empty: Bool

    static func mark(_ balance: ChainBalance?) -> String? {
        guard let balance else { return nil }
        return balance.holdings.map { "\($0.asset.id)=\($0.amount.decimalString)" }.sorted().joined(separator: ";")
    }

    static let activeLifetime: TimeInterval = 600
    static let emptyLifetime: TimeInterval = 12 * 3600

    func isStale(balanceMark now: String?, hasPending: Bool, at date: Date = Date()) -> Bool {
        if hasPending { return true }
        if let now, now != balanceMark { return true }
        let lifetime = empty && (now == nil || now == "") ? Self.emptyLifetime : Self.activeLifetime
        return date.timeIntervalSince(at) > lifetime
    }
}

/// O historico da carteira escolhida (o ActivityFeed do iOS): abre com o guardado e troca rede
/// por rede conforme cada uma responde. So pergunta a rede que pode ter mudado, no maximo 4 por
/// vez, as com saldo primeiro. Cada rede que responde vai para a interface pelo evento "atividade".
final class Atividade: @unchecked Sendable {
    static let shared = Atividade()

    private let trava = NSLock()
    private var carteiraID: UUID?
    private var porRede: [String: [ActivityEntry]] = [:]
    private var falhas: [Chain] = []
    private var indisponiveis: [(chain: Chain, motivo: String)] = []
    private var carregando = false
    /// A vez da leitura em curso: ida e volta (A, B, A) deixa a de antes de A parar e a nova de A ler (17/12/2026).
    private var vezDoCarregando: Sessao.Vez?
    private var lidaUmaVez = false
    private var restantes = 0
    private var geracao = 0

    static let leiturasParalelas = 4
    static let esperas: [UInt64] = [2, 5]

    /// Os envios feitos agora por este app que a leitura da rede ainda nao trouxe, por carteira: aparecem ja em "Pendentes" e
    /// saem quando a leitura traz o mesmo envio, ou depois de um dia (o sentHere do iOS, pedido do dono de 08/11/2026).
    private var enviadosAqui: [UUID: [ActivityEntry]] = [:]
    /// Na TON e na Aptos, as leituras que nao podem fechar um envio daqui, por carteira: as que ja fecharam um (uma leitura
    /// fecha um envio so, tambem nas chamadas seguintes) e as que ja estavam la quando o envio saiu (um envio igual de antes).
    /// Sai junto com o ultimo envio daqui da carteira (o claimedReads do iOS, revisao de seguranca, 08/11/2026).
    private var leiturasTomadas: [UUID: Set<String>] = [:]

    func anotarEnviado(_ entrada: ActivityEntry, carteira: UUID) {
        // Travado no meio do envio, ou com a carteira apagada: nada fica na memoria. De novo depois de anotar: o travar e o remover
        // mudam a fase e a lista antes de chamar o esquecer, entao a linha anotada entre a primeira conferencia e o esquecer sai aqui.
        func aindaAqui() -> Bool { Sessao.shared.fase == .unlocked && Sessao.shared.metadata.wallets.contains { $0.id == carteira } }
        guard aindaAqui() else { return }
        let mostrada = trava.withLock { () -> Bool in
            if carteiraID == carteira, let familia = Chain.find(entrada.chainID)?.family, familia == .ton || familia == .aptos {
                leiturasTomadas[carteira, default: []].formUnion((porRede[entrada.chainID] ?? []).map(\.id))
            }
            enviadosAqui[carteira, default: []].removeAll { $0.hash.lowercased() == entrada.hash.lowercased() }
            enviadosAqui[carteira, default: []].append(entrada)
            return carteiraID == carteira
        }
        guard aindaAqui() else {
            trava.withLock { enviadosAqui[carteira]?.removeAll { $0.hash.lowercased() == entrada.hash.lowercased() } }
            return
        }
        if mostrada { emitir() }
    }

    /// A rede respondeu sobre um envio feito aqui: a linha muda de situacao ate a leitura da rede trazer a de verdade.
    func assentarEnviado(hash: String, carteira: UUID, situacao: ActivityEntry.Status) {
        let mudou = trava.withLock { () -> Bool in
            guard let indice = enviadosAqui[carteira]?.firstIndex(where: { $0.hash.lowercased() == hash.lowercased() }),
                  let velha = enviadosAqui[carteira]?[indice] else { return false }
            enviadosAqui[carteira]?[indice] = ActivityEntry(
                id: velha.id, chainID: velha.chainID, direction: velha.direction, asset: velha.asset, amount: velha.amount,
                counterparty: velha.counterparty, date: velha.date, status: situacao, fee: velha.fee, hash: velha.hash, suspicious: false,
                receivedAsset: velha.receivedAsset, receivedAmount: velha.receivedAmount
            )
            return true
        }
        if mudou { emitir() }
    }

    /// O envio sem resposta que a rede nunca mostrou, vencido o prazo: a linha pendente sai.
    func retirarEnviado(hash: String, carteira: UUID) {
        let mudou = trava.withLock { () -> Bool in
            guard let antes = enviadosAqui[carteira]?.count else { return false }
            enviadosAqui[carteira]?.removeAll { $0.hash.lowercased() == hash.lowercased() }
            return enviadosAqui[carteira]?.count != antes
        }
        if mudou { emitir() }
    }

    func esquecer(carteira: UUID? = nil) {
        trava.withLock {
            // Os envios feitos aqui saem junto: travar ou apagar nao deixa endereco nenhum na memoria. Ao remover uma carteira,
            // so os dela, como o forget do iOS: o envio pendente da outra continua em "Pendentes" (revisao de seguranca,
            // 08/11/2026). A leitura em curso e sempre a da carteiraID: de outra, nao ha nada a parar.
            if let carteira {
                enviadosAqui[carteira] = nil
                leiturasTomadas[carteira] = nil
                guard carteira == carteiraID else { return }
            } else {
                enviadosAqui = [:]
                leiturasTomadas = [:]
            }
            carteiraID = nil
            porRede = [:]
            falhas = []
            indisponiveis = []
            lidaUmaVez = false
            geracao += 1
        }
    }

    // MARK: O retrato

    struct Item: Encodable {
        let id: String, rede: String, redeNome: String, redeCoingecko: String, direcao: String
        let simbolo: String, coingecko: String?, casas: Int, custom: Bool, quantidade: String
        let contraparte: String?, data: Date, situacao: String, nota: String?
        let taxa: String?, simboloNativo: String, casasNativas: Int, hash: String
        let recebidoSimbolo: String?, recebidoCoingecko: String?, recebidoCasas: Int?, recebidoQuantidade: String?, recebidoCustom: Bool
        let explorador: String, urlDoExplorador: String?
        let conferivel: Bool
        /// O "Para" de um envio que este app mesmo fez (`sentTo`), confirmado e sem marca de suspeito: so ele copia, e o que
        /// copia e o endereco que o envio gravou, nao o texto do indexador (o copyableRecipient do iOS, pedido do dono de
        /// 08/11/2026). Um envio falso do envenenamento nunca passou pelo envio.
        let paraCopiar: String?
        /// A rede tem tag ou memo, que nao vai junto ao copiar.
        let comTag: Bool
    }

    struct SemHistorico: Encodable { let rede: String; let nome: String; let coingecko: String; let explorador: String; let url: String? }

    struct Retrato: Encodable {
        let carregando: Bool
        let lidaUmaVez: Bool
        let restantes: Int
        let falhas: [String]
        let semHistorico: [SemHistorico]
        let suspeitas: Int
        let itens: [Item]
        let redes: Int
    }

    func mostrar() -> Retrato {
        let metadata = Sessao.shared.metadata
        guard let wallet = metadata.selectedWallet else {
            return Retrato(carregando: false, lidaUmaVez: true, restantes: 0, falhas: [], semHistorico: [], suspeitas: 0, itens: [], redes: 0)
        }
        trava.withLock {
            if carteiraID != wallet.id {
                carteiraID = wallet.id
                // A leitura da carteira de antes para aqui: os itens dela nao entram na tela nem no cache desta (revisao
                // da decima terceira passada; no iOS, o load sobe a geracao).
                geracao += 1
                carregando = false
                restantes = 0
                let guardado = (metadata.activityCache?[wallet.id] ?? []).compactMap(\.entry)
                porRede = Dictionary(grouping: guardado, by: \.chainID)
                falhas = []
                indisponiveis = []
                lidaUmaVez = !guardado.isEmpty
            }
        }
        return retrato(wallet)
    }

    private func retrato(_ wallet: WalletMeta) -> Retrato {
        let saldos = Saldos.shared
        return trava.withLock {
            var todos = porRede.values.flatMap { $0 }
            let lidos = Set(todos.map { $0.hash.lowercased() })
            let umDia = Date().addingTimeInterval(-24 * 3600)
            // Cada movimentacao lida responde por um envio daqui no maximo: dois envios iguais seguidos sao duas linhas.
            var tomadas = leiturasTomadas[wallet.id] ?? []
            // As leituras sao da carteiraID: com outra carteira ja escolhida e a dela ainda nao carregada, as linhas locais
            // ficam como estao (uma transferencia entre duas carteiras do dono tem o mesmo hash), como o shownWalletID do iOS.
            if carteiraID == wallet.id {
            enviadosAqui[wallet.id] = enviadosAqui[wallet.id]?.filter { local in
                guard !lidos.contains(local.hash.lowercased()), local.date > umDia else { return false }
                // So pelo hash: a regra de valor escondia um envio diferente de mesmo valor (dois pagamentos de 100 USDT seguidos).
                // Na TON e na Aptos, o hash que a leitura traz nao e o do envio: o mesmo envio pela rede, ativo, valor, destino e
                // hora, de uma leitura que nao e suspeita (revisao de seguranca, 08/11/2026).
                guard let chain = Chain.find(local.chainID), chain.family == .ton || chain.family == .aptos,
                      let para = local.counterparty, let chave = Address.canonicalRecipient(para, chain: chain) else { return true }
                let igual = todos.first { lido in
                    !tomadas.contains(lido.id) && lido.chainID == local.chainID && lido.direction == .sent && !lido.suspicious
                        && lido.asset?.id == local.asset?.id && lido.amount == local.amount
                        && lido.date >= local.date.addingTimeInterval(-120) && lido.date <= local.date.addingTimeInterval(24 * 3600)
                        && lido.counterparty.flatMap { Address.canonicalRecipient($0, chain: chain) } == chave
                }
                guard let igual else { return true }
                tomadas.insert(igual.id)
                return false
            }
            leiturasTomadas[wallet.id] = enviadosAqui[wallet.id]?.isEmpty == false ? tomadas : nil
            todos += enviadosAqui[wallet.id] ?? []
            }
            // Os envios sem resposta gravados (`EnviosSemResposta`): a linha segue em "Pendentes" depois de travar ou de o app
            // fechar, ate a rede dizer se o envio saiu ou o prazo vencer. A que a memoria ou a leitura da rede ja mostra nao repete.
            let mostrados = Set(todos.map { $0.hash.lowercased() })
            todos += EnviosSemResposta.linhas(Sessao.shared.metadata, carteira: wallet.id).filter { !mostrados.contains($0.hash.lowercased()) }
            let itens = todos.filter { !$0.suspicious }.sorted { $0.date > $1.date }.compactMap { item(wallet, $0) }
            // Redes sem historico publico: so as em que a carteira tem saldo.
            let sem = indisponiveis.filter { saldos.saldo($0.chain, carteira: wallet.id)?.holdings.contains { !$0.amount.isZero } == true }
                .map { par -> SemHistorico in
                    let url = wallet.account(par.chain).flatMap { par.chain.explorerURL(address: $0.address)?.absoluteString }
                    return SemHistorico(rede: par.chain.id, nome: par.chain.name, coingecko: par.chain.coingeckoID, explorador: par.chain.explorerName, url: url)
                }
            return Retrato(carregando: carregando, lidaUmaVez: lidaUmaVez, restantes: restantes, falhas: falhas.map(\.name).sorted(), semHistorico: sem,
                           suspeitas: todos.filter(\.suspicious).count, itens: itens, redes: wallet.accounts.count)
        }
    }

    private func item(_ wallet: WalletMeta, _ entrada: ActivityEntry) -> Item? {
        guard let chain = Chain.find(entrada.chainID) else { return nil }
        let (situacao, nota): (String, String?)
        switch entrada.status {
        case .pending(let detalhe): (situacao, nota) = ("pendente", detalhe)
        case .confirmed: (situacao, nota) = ("confirmada", nil)
        case .failed(let motivo): (situacao, nota) = ("falhou", motivo)
        }
        let asset = entrada.asset
        return Item(
            id: entrada.id, rede: chain.id, redeNome: chain.name, redeCoingecko: chain.coingeckoID, direcao: entrada.direction.rawValue,
            simbolo: asset?.symbol ?? chain.nativeSymbol, coingecko: entrada.suspicious ? nil : asset?.coingeckoID ?? (asset == nil ? chain.coingeckoID : nil),
            casas: asset?.decimals ?? chain.nativeDecimals, custom: asset?.origin != nil || entrada.suspicious, quantidade: entrada.amount.decimalString,
            contraparte: entrada.counterparty, data: entrada.date, situacao: situacao, nota: nota, taxa: entrada.fee?.decimalString,
            simboloNativo: chain.nativeSymbol, casasNativas: chain.nativeDecimals, hash: entrada.hash,
            recebidoSimbolo: entrada.receivedAsset?.symbol, recebidoCoingecko: Self.logoDoRecebido(entrada), recebidoCasas: entrada.receivedAsset?.decimals,
            recebidoQuantidade: entrada.receivedAmount?.decimalString, recebidoCustom: entrada.receivedAsset?.origin != nil,
            explorador: chain.explorerName, urlDoExplorador: chain.explorerURL(tx: entrada.hash)?.absoluteString,
            conferivel: entrada.direction == .received && chain.family == .evm && entrada.status == .confirmed,
            paraCopiar: Self.paraCopiar(entrada, chain: chain), comTag: chain.destinationTag != .none
        )
    }

    /// A mesma conta pela identidade da rede (caixa, forma crua ou amigavel da TON), devolvendo o endereco gravado no envio.
    private static func paraCopiar(_ entrada: ActivityEntry, chain: Chain) -> String? {
        guard entrada.direction == .sent, !entrada.suspicious, entrada.status == .confirmed, let para = entrada.counterparty,
              let enviados = Sessao.shared.metadata.sentTo[chain.id], let chave = Address.canonicalRecipient(para, chain: chain),
              // Nunca o endereco de uma conta deste celular com outra chave no controle (revisao de seguranca de 15/11/2026).
              Sessao.shared.metadata.wallets.donaMarcada(de: para, on: chain) == nil else { return nil }
        return enviados.first { Address.canonicalRecipient($0, chain: chain) == chave }
    }

    private func emitir() {
        guard let wallet = Sessao.shared.metadata.selectedWallet, let json = try? Nucleo.json(retrato(wallet)) else { return }
        Eventos.emitir("atividade", json)
    }

    // MARK: A leitura

    private typealias Trabalho = (chain: Chain, account: DerivedAccount, source: any ActivitySource, usage: UTXOUsage?)

    enum Resultado: Sendable {
        case itens([ActivityEntry])
        case indisponivel(String)
        case falhou
    }

    func atualizar(forcar: Bool) async {
        _ = mostrar()
        // A vez da carteira (17/12/2026): outra escolhida (a com passphrase, por exemplo) ou travado no meio, nenhuma rede mais
        // desta leitura vai a rede, e o cache nao e gravado pela metade; a proxima abertura dela le de novo.
        guard let escolhida = Sessao.shared.metadata.selectedWallet, let vez = Sessao.shared.vez, vez.carteira == escolhida.id else { return }
        let segue = { Sessao.shared.aindaNa(vez) }
        // De ou para uma carteira com passphrase, o primeiro pedido espera o intervalo da troca (`IntervaloDaTroca`).
        guard let licenca = await IntervaloDaTroca.shared.licenca(escolhida, enquanto: segue) else { return }
        defer { IntervaloDaTroca.shared.terminou(licenca) }
        // Os envios sem resposta desta carteira perguntam a rede a cada atualizacao: o que confirmou ou falhou sai de
        // "Pendentes" e libera a conta sem o dono ter de abrir outro envio.
        if Sessao.shared.metadata.unsureSends?.contains(where: { $0.wallet == escolhida.id }) == true {
            await EnviosSemResposta.podar(carteira: escolhida.id, vez: vez)
            emitir()
        }
        let metadata = Sessao.shared.metadata
        guard segue(), let wallet = metadata.selectedWallet, wallet.id == escolhida.id else { return }
        let (minha, emCurso) = trava.withLock { () -> (Int, Bool) in
            if carregando, carteiraID == wallet.id, vezDoCarregando == vez { return (geracao, true) }
            geracao += 1
            carregando = true
            vezDoCarregando = vez
            return (geracao, false)
        }
        guard !emCurso else { return }
        defer {
            trava.withLock { if geracao == minha { carregando = false; restantes = 0 } }
            emitir()
        }
        let desligadas = metadata.settings.disabledChainIDs
        let trabalhos: [Trabalho] = wallet.accounts.compactMap { conta in
            guard let chain = Chain.find(conta.chainID), !desligadas.contains(chain.id), let source = ActivitySources.source(for: chain) else { return nil }
            return (chain, conta, source, wallet.utxoUsage[chain.id])
        }
        let ativas = Set(trabalhos.map(\.chain.id))
        var registros = metadata.activityFetched?[wallet.id] ?? [:]
        let saldos = Dictionary(uniqueKeysWithValues: trabalhos.compactMap { t in Saldos.shared.saldo(t.chain, carteira: wallet.id).map { (t.chain.id, $0) } })
        let ler: [Trabalho] = trava.withLock {
            porRede = porRede.filter { ativas.contains($0.key) }
            return trabalhos.filter { t in forcar || precisaLer(t.chain, registro: registros[t.chain.id], saldo: saldos[t.chain.id]) }
                .sorted { prioridade($0.chain, saldos) > prioridade($1.chain, saldos) }
        }
        var pendentes = ler
        var falharam: [Chain] = []
        var semHistorico: [(chain: Chain, motivo: String)] = []
        for tentativa in 0...Self.esperas.count {
            if tentativa > 0 { try? await Task.sleep(nanoseconds: Self.esperas[tentativa - 1] * 1_000_000_000) }
            guard segue() else { return }
            guard trava.withLock({ geracao == minha }), !pendentes.isEmpty else { break }
            trava.withLock { restantes = pendentes.count }
            falharam = []
            await withTaskGroup(of: (Chain, Resultado).self) { grupo in
                var fila = pendentes[...]
                func proxima() {
                    // Outra carteira escolhida: nenhuma rede mais desta (as que ja sairam terminam).
                    guard segue(), let (chain, conta, source, uso) = fila.popFirst() else { return }
                    grupo.addTask { (chain, await Self.ler(source, chain: chain, account: conta, usage: uso)) }
                }
                for _ in 0..<Self.leiturasParalelas { proxima() }
                for await (chain, resultado) in grupo {
                    proxima()
                    let valida = trava.withLock { () -> Bool in
                        restantes -= 1
                        guard geracao == minha else { return false }
                        switch resultado {
                        case .itens(let itens):
                            porRede[chain.id] = itens
                            registros[chain.id] = ActivityFetch(at: Date(), balanceMark: ActivityFetch.mark(saldos[chain.id]), empty: itens.isEmpty)
                        case .indisponivel(let motivo):
                            porRede[chain.id] = nil
                            semHistorico.append((chain, motivo))
                        case .falhou:
                            falharam.append(chain)
                        }
                        falhas = falharam.sorted { $0.name < $1.name }
                        indisponiveis = semHistorico.sorted { $0.chain.name < $1.chain.name }
                        return true
                    }
                    if valida { emitir() }
                }
            }
            pendentes = ler.filter { t in falharam.contains { $0.id == t.chain.id } }
        }
        // Parou na troca de carteira: o cache e as horas das redes nao sao gravados pela metade.
        guard segue() else { return }
        // A guarda e a leitura do historico na mesma trava: uma troca de carteira entre as duas punha o da outra no cache
        // desta (revisao da decima terceira passada).
        guard let todos = trava.withLock({ () -> [ActivityEntry]? in
            guard geracao == minha, carteiraID == wallet.id else { return nil }
            lidaUmaVez = true
            return Array(porRede.values.flatMap { $0 }.sorted { $0.date > $1.date }.prefix(CachedActivity.limit))
        }) else { return }
        guard !ler.isEmpty else { return }
        try? Sessao.shared.alterar { metadata in
            // So a carteira que ainda existe: a removida no meio da leitura nao volta a ter historico gravado.
            guard metadata.wallets.contains(where: { $0.id == wallet.id }) else { return }
            var cache = metadata.activityCache ?? [:]
            cache[wallet.id] = todos.map(CachedActivity.init)
            metadata.activityCache = cache
            var lidas = metadata.activityFetched ?? [:]
            lidas[wallet.id] = registros
            metadata.activityFetched = lidas
        }
    }

    /// Chamar com a trava.
    private func precisaLer(_ chain: Chain, registro: ActivityFetch?, saldo: ChainBalance?) -> Bool {
        guard let registro else { return true }
        if porRede[chain.id] == nil, !registro.empty { return true }
        if ActivitySources.source(for: chain) is EVMUnavailableActivitySource { return true }
        let pendente = porRede[chain.id]?.contains { if case .pending = $0.status { return true } else { return false } } ?? false
        return registro.isStale(balanceMark: ActivityFetch.mark(saldo), hasPending: pendente)
    }

    /// Chamar com a trava. A rede com saldo, depois a com historico guardado, depois o resto.
    private func prioridade(_ chain: Chain, _ saldos: [String: ChainBalance]) -> Int {
        if saldos[chain.id]?.holdings.isEmpty == false { return 2 }
        if porRede[chain.id]?.isEmpty == false { return 1 }
        return 0
    }

    private static func ler(_ source: any ActivitySource, chain: Chain, account: DerivedAccount, usage: UTXOUsage?) async -> Resultado {
        do {
            return .itens(try await source.history(chain: chain, account: account, usage: usage))
        } catch SendEngineError.unavailable(let motivo) {
            return .indisponivel(motivo)
        } catch {
            return .falhou
        }
    }

    // MARK: Conferir um recebimento

    /// Recebimento EVM que o indexador mostrou: "Confirmada" so depois de dois RPCs mostrarem o
    /// valor chegando a esta conta.
    func conferir(_ id: String) async -> (String, UInt64?) {
        let (entrada, dono) = trava.withLock { () -> (ActivityEntry?, String?) in
            let entrada = porRede.values.flatMap { $0 }.first { $0.id == id }
            let dono = entrada.flatMap { e in Chain.find(e.chainID) }.flatMap { Sessao.shared.metadata.selectedWallet?.account($0)?.address }
            return (entrada, dono)
        }
        guard let entrada, let chain = Chain.find(entrada.chainID), chain.family == .evm, let dono, let owner = try? EVMAddress(dono) else { return ("falhou", nil) }
        var contrato: EVMAddress?
        if case .token(let endereco)? = entrada.asset?.kind { contrato = try? EVMAddress(endereco.lowercased()) }
        if entrada.asset?.kind != .native, contrato == nil { return ("interna", nil) }
        guard let resultado = try? await EVMReader.shared.verifyIncoming(chain: chain, hash: entrada.hash, owner: owner, contract: contrato, amount: entrada.amount) else {
            return ("falhou", nil)
        }
        switch resultado {
        case .confirmed(let confirmacoes): return ("conferida", confirmacoes)
        case .notFound: return ("naoEncontrada", nil)
        case .mismatch: return ("naoConfere", nil)
        default: return ("interna", nil)
        }
    }

    /// O id da moeda recebida numa troca, para a logo: nada no suspeito, e fora da lista so com a lista embarcada
    /// confirmando o contrato (rodada 5 da revisao de seguranca; a tela mostra a logo do pacote por esse id).
    static func logoDoRecebido(_ entrada: ActivityEntry) -> String? {
        guard !entrada.suspicious, let ativo = entrada.receivedAsset, let id = ativo.coingeckoID else { return nil }
        if ativo.origin == nil { return id }
        return Receber.lista()?.confirms(id: id, asset: ativo) == true ? id : nil
    }
}
