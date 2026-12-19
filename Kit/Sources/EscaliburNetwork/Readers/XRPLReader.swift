import EscaliburChains
import EscaliburCore
import Foundation

/// Leitura de estado, transmissao e historico do XRP Ledger, pela API JSON-RPC do
/// rippled (POST, endereco sempre no corpo).
///
/// Consenso: as leituras da conta e do destino vem de dois donos diferentes **no mesmo ledger
/// validado**, fixado pelas pontas validadas de dois donos perto uma da outra (`pinnedPair`).
/// No mesmo ledger, dois servidores honestos dao o mesmo Sequence, saldo e flags, e qualquer
/// diferenca e mentira ou defeito: a leitura e recusada, e o terceiro dono nao desempata.
public actor XRPLReader {
    public static let shared = XRPLReader()

    let transport: ReaderTransport
    let pool: ProviderPool
    /// Quanto a terceira ponta pode demorar depois que duas ja provaram estar em dia (`gatherHeads`).
    let headGrace: Duration

    public init(transport: ReaderTransport = HTTPClient.shared, providers: [ProviderPool.Provider] = Endpoints.xrpl,
                headGrace: Duration = XRPLReader.headGrace) {
        self.transport = transport
        self.pool = ProviderPool(providers, draws: transport.drawsProviders)
        self.headGrace = headGrace
    }

    /// Rede principal. `network_id` diferente disso no `server_info` e servidor de outra
    /// rede (testnet 1, devnet 2, sidechains acima de 1024).
    static let mainnetNetworkID: UInt64 = 0
    /// Ledger validado com mais de um minuto e servidor atrasado: o LastLedgerSequence
    /// sairia velho e a sequence tambem.
    static let maxValidatedAge: UInt64 = 60
    /// Faixas de sanidade das reservas (hoje 1 XRP e 0,2 XRP). Mudam por votacao, entao
    /// nao sao constantes do plano; mas 100 XRP de base ou 10 XRP por objeto seriam
    /// servidor mentindo para travar a conta.
    static let maxReserveBase = BigUInt(100_000_000)
    static let maxReserveIncrement = BigUInt(10_000_000)
    static let healthyStates: Set<String> = ["full", "proposing", "validating"]

    // MARK: Estado para o plano

    /// `server_info` (ledger validado, reservas em drops) e `fee` (`open_ledger_fee`), do
    /// mesmo servidor. O teto da taxa fica com `XRPLPlanner` (1.000 drops).
    public func ledgerState() async throws -> XRPLLedgerState {
        let transport = self.transport
        return try await Quorum.first(await pool.available(), pool: pool) { provider in
            let info = try Self.checked(try await Self.call(transport, provider.baseURL, "server_info", [:]), "server_info")
            let fee = try Self.checked(try await Self.call(transport, provider.baseURL, "fee", [:]), "fee")
            return try Self.parseLedgerState(serverInfo: info, fee: fee)
        }
    }

    /// `account_info` do dono em dois servidores, no mesmo ledger validado. As duas
    /// leituras de Sequence vao para o plano, que exige que sejam iguais.
    ///
    /// Auditoria 6 de 18/12/2026, I8: `strictLedger` (a prova pelo `Sequence` da conta, `XRPLTradeEngine.sequenceProof`): cada
    /// resposta tem de trazer o `ledger_index` (o pedido) e `validated: true`. A que vem sem o `ledger_index` nao conta como
    /// leitura daquele dono (antes valia, e a prova de ausencia se apoiava num ledger que o dono nao disse). Fora da prova, como
    /// sempre (o `ledger_index` informado tem de ser o pedido; ausente, aceito).
    public func accountState(address: String, strictLedger: Bool = false) async throws -> XRPLAccountState {
        guard XRPLAddress.accountID(address) != nil else { throw ReaderError.invalidInput("endereco") }
        let readings = try await pinnedPair { provider, ledger in
            try await self.accountReading(provider, address: address, ledger: ledger, strictLedger: strictLedger)
        }
        guard case .found(let first) = readings[0].value, case .found(let second) = readings[1].value else {
            if case .notFound = readings[0].value, case .notFound = readings[1].value { throw ReaderError.accountNotFound }
            throw ReaderError.providersDisagree(field: "account_info")
        }
        guard first.balance == second.balance, first.ownerCount == second.ownerCount, first.flags == second.flags else {
            throw ReaderError.providersDisagree(field: "account_info")
        }
        return XRPLAccountState(
            address: address, sequenceReadings: [first.sequence, second.sequence],
            balance: first.balance, ownerCount: first.ownerCount, flags: first.flags, ledgerIndex: readings[0].ledger
        )
    }

    /// Outra chave com poder sobre a conta do dono: a `RegularKey` ou uma lista de assinantes (`SignerList`), que
    /// assinam no lugar da chave da frase. Dois servidores no mesmo ledger validado; `nil` quando discordam. Conta que
    /// ainda nao existe nao tem nenhuma das duas (auditoria 8, 14/11/2026).
    /// `everyone`: a conta ja tem a marca, e "limpa" so vale com todos os donos que respondem (pelo menos tres, ou todos), cada
    /// um no ultimo ledger validado dele, e nao no fixado por dois (rodada 2 da auditoria 8).
    public func foreignControl(address: String, everyone: Bool = false) async throws -> Bool? {
        guard XRPLAddress.accountID(address) != nil else { throw ReaderError.invalidInput("endereco") }
        let transport = self.transport
        if everyone {
            return try await Quorum.unanimous(await pool.available(), pool: pool) { provider in
                let ledger = try Self.parseValidatedLedger(try Self.checked(try await Self.call(transport, provider.baseURL, "ledger", [
                    "ledger_index": .string("validated"),
                ]), "ledger"))
                let result = try await Self.call(transport, provider.baseURL, "account_info", [
                    "account": .string(address), "ledger_index": .int(ledger), "signer_lists": .bool(true),
                ])
                return try Self.parseControl(result, address: address, ledger: ledger)
            }
        }
        let readings = try await pinnedPair { provider, ledger in
            let result = try await Self.call(transport, provider.baseURL, "account_info", [
                "account": .string(address), "ledger_index": .int(ledger), "signer_lists": .bool(true),
            ])
            return try Self.parseControl(result, address: address, ledger: ledger)
        }
        guard readings.count >= 2, readings.allSatisfy({ $0.value == readings[0].value }) else { return nil }
        return readings[0].value
    }

    /// A `RegularKey` na conta, ou alguma lista de assinantes: dentro de `account_data` (API 1) ou ao lado dele (API 2).
    static func parseControl(_ result: StrictJSON, address: String, ledger: UInt32) throws -> Bool {
        guard case .found = try parseAccountInfo(result, address: address, ledger: ledger) else { return false }
        let data = try result.field("account_data", "account_info")
        if data.optionalField("RegularKey") != nil { return true }
        // Pedidas, as listas vem sempre (vazias, sem nenhuma): sem o campo, a resposta nao diz e e erro, e nao "limpa" (rodada 1).
        let lists = [data.optionalField("signer_lists"), result.optionalField("signer_lists")].compactMap { $0 }
        guard !lists.isEmpty else { throw ReaderError.malformed(field: "account_info.signer_lists") }
        for list in lists where try !list.array("account_info.signer_lists").isEmpty { return true }
        return false
    }

    /// O destino em dois servidores, no mesmo ledger: existe? com que flags? Com
    /// lsfDepositAuth, `deposit_authorized` (origem = dono) nos dois.
    ///
    /// `address` pode ser r... ou X-address; o estado sai com o r... correspondente, que
    /// e o que `XRPLPlanner.planSend` confere.
    public func destinationState(address: String, source: String) async throws -> XRPLDestinationState {
        guard case .success(let resolved) = Address.validate(address, for: .xrpl),
              XRPLAddress.accountID(source) != nil
        else { throw ReaderError.invalidInput("endereco") }
        let classic = resolved.address
        let readings = try await pinnedPair { provider, ledger in
            try await self.accountReading(provider, address: classic, ledger: ledger)
        }
        let mapped: [XRPLDestinationState.Reading] = readings.map {
            switch $0.value {
            case .notFound: return .notFound
            case .found(let account): return .found(flags: account.flags)
            }
        }
        var preauthorized = false
        if case .found(let flags) = mapped[0], flags & XRPLAccountFlags.depositAuth != 0 {
            let ledger = readings[0].ledger
            let transport = self.transport
            preauthorized = try await Quorum.agree(await pool.available(), pool: pool, field: "deposit_authorized") { provider in
                let result = try Self.checked(try await Self.call(transport, provider.baseURL, "deposit_authorized", [
                    "source_account": .string(source), "destination_account": .string(classic), "ledger_index": .int(ledger),
                ]), "deposit_authorized")
                return try result.field("deposit_authorized", "deposit_authorized").bool("deposit_authorized.deposit_authorized")
            }
        }
        return XRPLDestinationState(address: classic, readings: mapped, depositPreauthorized: preauthorized)
    }

    // MARK: Transmissao e acompanhamento

    /// `submit` com o `tx_blob`. Um servidor basta (ele repassa a rede); o proximo so e
    /// tentado se o primeiro nao respondeu. Recusa do motor (tef, tem, tel, ter) e
    /// definitiva e volta como `broadcastRejected`.
    public func broadcast(_ signed: SignedTransaction) async throws -> BroadcastReceipt {
        // O id e SHA512Half("TXN\0" + blob): conferido aqui para o acompanhamento seguir
        // exatamente a transacao que foi assinada.
        guard signed.chainID == Chain.xrpl.id, Hex.decode(signed.encoded) == signed.raw,
              Hex.encode(Hash.sha512Half([0x54, 0x58, 0x4E, 0x00] + signed.raw)).uppercased() == signed.id.uppercased()
        else { throw ReaderError.broadcastMismatch }
        var lastError: Error = ReaderError.notEnoughProviders(needed: 1, got: 0)
        for provider in await pool.available() {
            do {
                let result = try Self.checked(
                    try await Self.call(transport, provider.baseURL, "submit", ["tx_blob": .string(signed.encoded)]), "submit"
                )
                let engine = try Self.parseSubmit(result, expectedID: signed.id)
                await pool.reportSuccess(provider)
                return BroadcastReceipt(chainID: Chain.xrpl.id, id: signed.id.uppercased(), acceptedBy: [provider.name], provisionalResult: engine)
            } catch let error as ReaderError {
                if case .broadcastRejected(.alreadyKnown, _) = error {
                    return BroadcastReceipt(chainID: Chain.xrpl.id, id: signed.id.uppercased(), acceptedBy: [provider.name])
                }
                if case .broadcastRejected = error { throw error }
                if case .broadcastMismatch = error { throw error }
                await Quorum.record(error, provider, pool)
                lastError = error
            } catch {
                await Quorum.record(error, provider, pool)
                lastError = error
            }
        }
        throw lastError
    }

    /// `tx` pelo hash. "Confirmada" com dois donos dizendo o mesmo. O veredito negativo (entrou e falhou, ou venceu sem
    /// entrar), que leva o dono a enviar de novo, so com todos os donos que respondem dizendo o mesmo, e pelo menos tres
    /// (`Quorum.everyoneSays`, pentest final, A4): antes valiam dois de tres. Com `lastLedgerSequence`, "nao achado" com
    /// a busca completa ate ele vira `failed("expired")`: depois desse ledger a transacao nao entra mais.
    public func status(of hash: String, lastLedgerSequence: UInt32? = nil) async throws -> TransactionStatus {
        guard let bytes = Hex.decode(hash), bytes.count == 32 else { throw ReaderError.invalidInput("hash") }
        var params: [String: StrictJSON] = ["transaction": .string(hash.uppercased()), "binary": .bool(false)]
        if let last = lastLedgerSequence {
            params["min_ledger"] = .int(last > 500 ? last - 500 : 1)
            params["max_ledger"] = .int(last)
        }
        let frozen = params
        let transport = self.transport
        let providers = await pool.available()
        let dated = lastLedgerSequence != nil
        let read: @Sendable (Provider) async throws -> TransactionStatus = { provider in
            let status = try Self.parseTxStatus(try await Self.call(transport, provider.baseURL, "tx", frozen))
            // c-217: o `searched_all` so diz algo da pergunta com o intervalo (`min_ledger`/`max_ledger`). Sem ele, o servidor
            // que o mandasse nao prova nada, e a resposta e so "nao achada": "venceu" nunca sai da pergunta sem o prazo.
            if !dated, status == .failed(reason: "expired") { return .notFound }
            return status
        }
        let readings = try await Quorum.collect(providers, pool: pool, count: 2, read).map(\.value)
        if readings[0] == readings[1], readings[0].isFinal {
            guard case .failed = readings[0] else { return readings[0] }
            // A falha e a vencida: todos os donos, nao so os dois sorteados. Sem todos, ninguem sabe ainda: erro de leitura, e
            // nao "pendente". A tela segue perguntando do mesmo jeito, e o registro dos envios sem resposta fica em "sem
            // resposta" (a conta segurada) em vez de "a rede conhece", que soltava a conta por uma transacao vencida que
            // nunca entrou (revisao de 08/12/2026).
            // Tambem quem esta no banco do disjuntor (`ProviderPool.everyone`, B10 da revisao de 08/12/2026).
            guard await Quorum.everyoneSays(readings[0], await pool.everyone(), pool: pool, read) else {
                throw ReaderError.notEnoughProviders(needed: Quorum.floorOfEveryone(pool), got: 2)
            }
            return readings[0]
        }
        if readings.contains(where: { $0 != .notFound }) { return .pending }
        return .notFound
    }

    /// c-216: o ledger validado de todos os donos (os mesmos do "todos dizem" do `status`, tambem os do banco do disjuntor, e
    /// pelo menos tres, ou todos os da lista se forem menos) ja chegou em `ledger`, lido a parte da resposta do `tx` com o
    /// `ledger` "validated" de cada um: vale a menor ponta, e a resposta que falha, ou que vem com o aviso de servidor atrasado,
    /// nao conta. A documentacao do `tx` nao diz o que o servidor responde com o `max_ledger` alem do ultimo ledger validado
    /// dele; esta leitura nao depende disso. O `complete_ledgers` nao e conferido: o `searched_all` ja e, pela documentacao, a
    /// busca em todos os ledgers pedidos.
    public func everyoneValidatedThrough(_ ledger: UInt32) async -> Bool {
        await validatedHeads(through: ledger) == .through
    }

    /// O que as pontas validadas de todos os donos dizem de `ledger` (CI de d025400b, suite "Veredito negativo sem todos os
    /// donos"): todas ja chegaram; todos responderam e alguma ainda nao chegou; ou faltou resposta (um dono fora do ar, no banco
    /// do disjuntor sem responder, ou com o aviso de servidor atrasado). So o primeiro prova; o ultimo nao diz nada.
    public enum HeadsReading: Sendable, Equatable { case through, below, unanswered }

    /// Os mesmos donos e o mesmo piso do `Quorum.everyoneSays` (pelo menos tres, ou todos os da lista se forem menos, tambem
    /// os do banco do disjuntor), separando "alguma ponta abaixo" de "faltou resposta".
    public func validatedHeads(through ledger: UInt32) async -> HeadsReading {
        let transport = self.transport
        let everyone = await pool.everyone()
        let (answers, _) = await Quorum.gather(everyone, pool: pool, count: everyone.count, firstWave: 2) { provider in
            guard let head = try await Self.validatedHead(transport, provider.baseURL) else { throw ReaderError.staleLedgerOrClock }
            return head.ledger >= ledger
        }
        // Cancelada no meio, nao diz nada com quem respondeu antes.
        if Task.isCancelled || answers.count < Quorum.floorOfEveryone(pool) { return .unanswered }
        return answers.allSatisfy(\.value) ? .through : .below
    }

    // MARK: Historico

    /// `account_tx` do dono, mais recente primeiro. Valor recebido sempre pelo
    /// `delivered_amount` (via `XRPLIncomingPayment`), com o pagamento parcial marcado.
    public func history(address: String) async throws -> ActivityPage {
        guard XRPLAddress.accountID(address) != nil else { throw ReaderError.invalidInput("endereco") }
        let transport = self.transport
        // So quem guarda o historico inteiro: o no podado (a Ankr guarda umas duas semanas) devolveria uma pagina curta como se
        // fosse tudo.
        let archives = await pool.available().filter { !Endpoints.xrplPrunedHistory.contains($0.operatorName) }
        do {
            return try await Quorum.first(archives, pool: pool) { provider in
                let result = try Self.checked(try await Self.call(transport, provider.baseURL, "account_tx", [
                    "account": .string(address), "limit": .int(ActivityRules.pageSize), "api_version": .int(2),
                    "ledger_index_min": .number("-1"), "ledger_index_max": .number("-1"), "forward": .bool(false),
                ]), "account_tx")
                return try Self.parseHistory(result, owner: address)
            }
        } catch ReaderError.providerError(code: "actNotFound") {
            // A conta ainda nao existe no ledger (nunca recebeu a reserva): sem historico, e nao
            // "o XRP Ledger nao atualizou" (01/11/2026).
            return ActivityPage(chainID: Chain.xrpl.id, items: [], suspicious: SuspiciousSummary())
        }
    }

    // MARK: Leituras

    enum AccountReading: Sendable, Equatable {
        case notFound
        case found(Account)

        struct Account: Sendable, Equatable {
            let sequence: UInt32
            let balance: BigUInt
            let ownerCount: UInt32
            let flags: UInt32
        }
    }

    /// Uma leitura e o ledger validado em que ela foi feita.
    struct Pinned<T: Sendable & Equatable>: Sendable, Equatable {
        let value: T
        let ledger: UInt32
    }

    /// Duas leituras de donos diferentes no mesmo ledger validado. As leituras sao feitas por numero, porque os servidores
    /// Clio (s1 e s2 da Ripple) nao dizem em que ledger responderam quando a conta nao existe.
    ///
    /// O ledger sai das pontas validadas (`ledger`, sem o endereco do dono) de todos os donos (`gatherHeads`) e da regra do
    /// par (`pair`). O que ela garante, com o relogio do aparelho certo (a ate um minuto):
    /// - Um dono que mente sozinho nao faz o app aceitar nada: cada fato aceito vem de dois donos no mesmo ledger. Ele puxa
    ///   o ledger no maximo 20 para tras, ou nega a leitura. Junto de um honesto atrasado sem o aviso 2002, nao fixa ledger
    ///   velho: com a terceira ponta, o par fica longe da mais nova; sem ela, o atrasado nao prova estar em dia pelo
    ///   `close_time` (revisoes de 30/11/2026). A ponta do honesto do par fechou no maximo um minuto antes, pelo relogio, e o
    ///   ledger fixado fica ate 20 abaixo dela: com um mentiroso no par, o ledger aceito pode ter fechado uns 70 a 140 s antes.
    /// - Um mentiroso alto sozinho nao derruba os dois honestos em dia, e nao recebe o endereco nem como reserva.
    /// - Um dono atrasado ou parado (a Ripple horas atras, 29/11/2026) fica fora quando os outros dois fecham. Dois donos
    ///   atrasados juntos ha mais de um minuto recusam a leitura.
    /// Com o relogio do aparelho errado em mais de um minuto, nao ha corte cedo, e a leitura so sai com os tres respondendo e
    /// um par perto da ponta mais nova: um operador fora do ar, no banco, com o aviso 2002 ou com 429, ou um mentiroso alto,
    /// recusa a leitura. Nada velho e aceito; quando as duas pontas do par estao perto uma da outra e as duas longe do relogio,
    /// o erro e `staleLedgerOrClock`, que diz para conferir a data e a hora (o Receber continua tentando a cada 15 s). O mesmo
    /// pode acontecer com o relogio certo, raro, quando a rede fecha ledgers sem acordo de horario e o `close_time` fica grosso
    /// (a resolucao sobe ate 120 s). Dois donos combinados decidem, como antes.
    ///
    /// A leitura vai primeiro ao par escolhido; quem falha e trocado por um endereco que deu ponta entre o ledger fixado e 20
    /// acima dele. Quem nao deu ponta (pendurado, cortado, com erro ou com o 2002) nunca e reserva: um endereco morto na frente
    /// da reserva custava 10 s a cada leitura. Assim o endereco vai a dois donos, e ao terceiro so quando um dos dois falha.
    /// Pendente para a proxima versao: com duas pontas so, aceitar o par so a ate 4 ledgers um do outro (revisao 2, Y1).
    func pinnedPair<T: Sendable & Equatable>(
        _ read: @escaping @Sendable (Provider, UInt32) async throws -> T
    ) async throws -> [Pinned<T>] {
        let providers = await pool.available()
        let gathered = await Self.gatherHeads(providers, pool: pool, transport: transport, grace: headGrace)
        let heads = gathered.answers
        if heads.isEmpty, let lastError = gathered.lastError { throw lastError }
        let first: Int, second: Int, ledger: UInt32
        do {
            (first, second, ledger) = try Self.pair(heads.map(\.value), now: Date())
            clockDoubt.set(false)
        } catch ReaderError.staleLedgerOrClock {
            clockDoubt.set(true)
            throw ReaderError.staleLedgerOrClock
        }
        let chosen = [heads[first].provider, heads[second].provider]
        // Reserva so de quem deu ponta entre o ledger fixado e `maxLedgerGap` acima: quem esta atras nao tem a resposta, o
        // mentiroso alto nao e testemunha (revisao 1, X4), e quem nao deu ponta nenhuma (pendurado, cortado, com erro ou com o
        // 2002) nao recebe o endereco nem custa o timeout dele a cada leitura (lote 2, F1).
        let witnesses = gathered.witnesses.filter { $0.head.ledger >= ledger && $0.head.ledger - ledger <= Self.maxLedgerGap }.map(\.provider)
        let others = providers.filter { !chosen.contains($0) && witnesses.contains($0) }
        let readings = try await Quorum.collect(chosen + others, pool: pool, count: 2, drawn: false) { provider in
            try await read(provider, ledger)
        }
        return readings.map { Pinned(value: $0.value, ledger: ledger) }
    }

    /// Quanto a ultima ponta pode demorar depois que duas de donos diferentes ja provaram estar em dia (`freshPair`).
    public static let headGrace: Duration = .milliseconds(2_500)

    /// As pontas validadas, uma por dono, na ordem sorteada (`consensusOrder`). Todos os enderecos de uma vez, em paralelo
    /// (o reserva do mesmo dono corre junto, e nao depois do timeout do primeiro: s2 e s1 pendurados custavam 10 s mais 10 s).
    /// Vale a primeira ponta de cada dono; a resposta sem ponta (o aviso 2002) so fecha o dono quando nao sobra outro
    /// endereco dele pendente, para o 2002 de um servidor da Ripple nao cancelar o outro, em dia (lote 2, F3). A espera acaba
    /// quando todo dono esta fechado (os enderecos que faltam sao de donos fechados, e sao cancelados), ou `grace` depois que
    /// duas pontas de donos diferentes formam um par em dia pelo `close_time` (`freshPair`). Esse corte cedo nao abre o B1: o
    /// par so e aceito depois se os dois provarem estar em dia (`pair`, com menos de tres pontas), e com o relogio errado nao
    /// ha corte, so a espera normal. Quem ficou de fora pelo corte conta uma falha (tres seguidas tiram o host por 60 s, e
    /// depois o ciclo se repete), para a ponta pendurada nao custar o corte em toda leitura.
    ///
    /// `witnesses`: todo endereco que deu ponta, tambem o segundo do mesmo dono. So eles servem de reserva da leitura.
    static func gatherHeads(
        _ providers: [Provider], pool: ProviderPool, transport: ReaderTransport, grace: Duration
    ) async -> (answers: [(provider: Provider, value: Head?)], witnesses: [(provider: Provider, head: Head)], lastError: Error?) {
        enum Event: Sendable {
            case head(Int, Result<Head?, Error>)
            case grace
        }
        let order = pool.consensusOrder(providers)
        guard !order.isEmpty else { return ([], [], nil) }
        return await withTaskGroup(of: Event.self) { group in
            for (index, provider) in order.enumerated() {
                group.addTask {
                    do { return .head(index, .success(try await Self.validatedHead(transport, provider.baseURL))) } catch { return .head(index, .failure(error)) }
                }
            }
            // A resposta que vale de cada dono: a primeira com ponta, ou, sem nenhuma, a primeira sem ponta.
            var best: [String: (index: Int, head: Head?)] = [:]
            var witnesses: [(provider: Provider, head: Head)] = []
            var pending = Set(order.indices)
            var lastError: Error?
            var graceStarted = false
            var graceOver = false
            func closed(_ name: String) -> Bool {
                guard let answer = best[name] else { return false }
                return answer.head != nil || !pending.contains { order[$0].operatorName == name }
            }
            while let event = await group.next() {
                switch event {
                case .head(let index, .success(let value)):
                    pending.remove(index)
                    await pool.reportSuccess(order[index])
                    let name = order[index].operatorName
                    if let value { witnesses.append((order[index], value)) }
                    if best[name] == nil || (best[name]?.head == nil && value != nil) { best[name] = (index, value) }
                case .head(let index, .failure(let error)):
                    pending.remove(index)
                    await Quorum.record(error, order[index], pool)
                    lastError = error
                case .grace:
                    graceOver = true
                }
                let waiting = pending.filter { !closed(order[$0].operatorName) }
                if waiting.isEmpty || Task.isCancelled { break }
                if graceOver {
                    for index in waiting { await pool.reportFailure(order[index]) }
                    break
                }
                if !graceStarted, freshPair(best.values.map(\.head), now: Date()) {
                    graceStarted = true
                    group.addTask {
                        try? await Task.sleep(for: grace)
                        return .grace
                    }
                }
            }
            group.cancelAll()
            let answers = best.values.sorted { $0.index < $1.index }.map { (provider: order[$0.index], value: $0.head) }
            return (answers, witnesses, lastError)
        }
    }

    /// A ultima leitura fixada deste leitor foi recusada por `staleLedgerOrClock`, e nenhuma saiu depois: o Receber diz o
    /// motivo junto do aviso da conta nao conferida (iPhone e Android, pelo `shared`, o da conferencia de outra chave).
    public nonisolated var clockDoubted: Bool { clockDoubt.get() }
    nonisolated let clockDoubt = Flag()

    /// O texto do `staleLedgerOrClock`, o mesmo no Receber, no envio e na revisao.
    public static var clockText: String {
        kitText("A rede do XRP parece atrasada, ou a data e a hora deste aparelho estão erradas. Confira a data e a hora e tente de novo.")
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func get() -> Bool { lock.withLock { value } }
        func set(_ new: Bool) { lock.withLock { value = new } }
    }

    /// Duas pontas de donos diferentes perto uma da outra (ate `maxLedgerGap`), as duas fechadas a ate `freshHead` do relogio.
    static func freshPair(_ heads: [Head?], now: Date) -> Bool {
        let fresh = heads.compactMap { $0 }.filter { head in head.closed.map { abs(now.timeIntervalSince($0)) <= freshHead } ?? false }
        for (i, a) in fresh.enumerated() {
            for b in fresh.dropFirst(i + 1) where max(a.ledger, b.ledger) - min(a.ledger, b.ledger) <= maxLedgerGap { return true }
        }
        return false
    }

    /// Quantos ledgers validados as duas pontas podem diferir: uns 70 s. Mais que isso e servidor parado ou mentindo.
    static let maxLedgerGap: UInt32 = 20

    /// A ponta que prova que esta em dia: fechada ha no maximo um minuto pelo relogio do aparelho, para tras ou para a frente
    /// (o `close_time` e arredondado em 10 s, e o `maxValidatedAge` do plano tambem e um minuto).
    static let freshHead: TimeInterval = 60

    /// A ponta validada de um dono: o numero e quando fechou (`ledger.close_time`; nil quando o servidor nao diz).
    struct Head: Sendable, Equatable {
        let ledger: UInt32
        let closed: Date?
    }

    /// As pontas so com o numero: nenhuma prova que esta em dia, e so tres ou mais fixam um ledger.
    static func pair(_ heads: [UInt32?]) throws -> (first: Int, second: Int, ledger: UInt32) {
        try pair(heads.map { $0.map { Head(ledger: $0, closed: nil) } }, now: Date())
    }

    /// Das pontas de donos diferentes (nil: o dono avisou que pode estar atrasado), o par mais perto, ate `maxLedgerGap`; no
    /// empate, o mais novo. O ledger e a menor das duas. Com menos de duas pontas, `notEnoughProviders`; sem par aceito,
    /// `staleLedgerOrClock` quando algum par perto entre si tem as duas pontas longe do relogio, e senao
    /// `providersDisagree("ledger")`.
    ///
    /// Com tres pontas ou mais, o par tambem tem de estar perto da ponta mais nova, ate `maxLedgerGap` (reataque de
    /// 30/11/2026, B1): sem isso, um dono que mente copiando a ponta de um honesto atrasado sem o aviso 2002 fechava o par
    /// com ele, e o app lia horas atras. O par mais perto que fica longe da ponta mais nova da a vez ao seguinte (de pontas
    /// 100, 110 e 125, o par 110 e 125). Se nenhum par fica perto dela, a ponta mais nova e de um dono so, e so os relogios
    /// separam um mentiroso alto sozinho (os dois honestos estao em dia) de um honesto em dia contra um mentiroso e um
    /// atrasado: fica o par em que os dois fecharam a ate `freshHead` do relogio do aparelho. O atrasado da o proprio
    /// `close_time`, velho, e o mentiroso nao muda o dele. Ponta sem `close_time` nao prova nada.
    ///
    /// Com duas pontas so, a mais nova e a do proprio par, e nada a confere: o par so vale com os dois em dia pelo relogio
    /// (revisoes 1 e 2 de 30/11/2026, X1). Sem isso, o mentiroso que copia o honesto atrasado fixava ledger velho sempre que
    /// o terceiro estivesse fora do ar, no banco ou com o aviso 2002.
    ///
    /// O relogio nao decide com os tres em dia, nem com um atrasado abaixo do par. Errado em mais de um minuto, ele recusa a
    /// leitura com duas pontas so e com o mentiroso alto, e nunca faz aceitar ledger velho, a menos que esteja atrasado na
    /// mesma medida do honesto atrasado (dentro de um minuto, revisao 1, X2).
    static func pair(_ heads: [Head?], now: Date) throws -> (first: Int, second: Int, ledger: UInt32) {
        let usable = heads.compactMap { $0 }
        guard usable.count >= 2 else { throw ReaderError.notEnoughProviders(needed: 2, got: usable.count) }
        let newest = usable.map(\.ledger).max() ?? 0
        let witnessed = usable.count >= 3
        var candidates: [(first: Int, second: Int, gap: UInt32, ledger: UInt32)] = []
        for i in heads.indices {
            guard let a = heads[i]?.ledger else { continue }
            for j in heads.indices where j > i {
                guard let b = heads[j]?.ledger else { continue }
                let gap = max(a, b) - min(a, b)
                guard gap <= maxLedgerGap else { continue }
                candidates.append((i, j, gap, min(a, b)))
            }
        }
        candidates.sort { x, y in
            if x.gap != y.gap { return x.gap < y.gap }
            if x.ledger != y.ledger { return x.ledger > y.ledger }
            return (x.first, x.second) < (y.first, y.second)
        }
        func fresh(_ index: Int) -> Bool {
            guard let closed = heads[index]?.closed else { return false }
            return abs(now.timeIntervalSince(closed)) <= freshHead
        }
        let chosen = candidates.first { witnessed && newest - $0.ledger <= maxLedgerGap }
            ?? candidates.first { fresh($0.first) && fresh($0.second) }
        guard let chosen else {
            // Um par perto entre si com as duas pontas longe do relogio do aparelho, para tras ou para a frente: a rede atrasada
            // ou a hora do aparelho errada, e nao provedores discordando. A recusa e a mesma; o texto diz o que conferir (lote 2,
            // F2). Ponta sem `close_time` nao diz nada sobre o relogio.
            func farFromClock(_ index: Int) -> Bool {
                guard let closed = heads[index]?.closed else { return false }
                return abs(now.timeIntervalSince(closed)) > freshHead
            }
            if candidates.contains(where: { farFromClock($0.first) && farFromClock($0.second) }) { throw ReaderError.staleLedgerOrClock }
            throw ReaderError.providersDisagree(field: "ledger")
        }
        return (chosen.first, chosen.second, chosen.ledger)
    }

    /// A ponta validada de um servidor, ou nil quando ele avisa que pode estar atrasado: o Clio manda, ao lado do `result`,
    /// o aviso 2002 ("This server may be out of date"). O aviso 2001 ("This is a clio server") e de todo Clio, e nao conta.
    static func validatedHead(_ transport: ReaderTransport, _ url: URL) async throws -> Head? {
        let body: StrictJSON = .object(["method": .string("ledger"), "params": .array([.object(["ledger_index": .string("validated")])])])
        let json = try StrictJSON.parse(try await transport.send(.post(url, body)))
        let result = try checked(try json.field("result", "ledger"), "ledger")
        let ledger = try parseValidatedLedger(result)
        return warnsOutdated(json) ? nil : Head(ledger: ledger, closed: closeTime(result))
    }

    /// Quando a ponta fechou: `ledger.close_time`, em segundos desde 01/01/2000. Sem o campo, ou fora do formato, nil: a ponta
    /// conta para o par, mas nao prova que esta em dia (`pair`).
    static func closeTime(_ result: StrictJSON) -> Date? {
        guard let field = result.optionalField("ledger")?.optionalField("close_time"),
              let seconds = try? field.uint64("ledger.close_time") else { return nil }
        return Date(timeIntervalSince1970: XRPLPlanner.rippleEpoch + TimeInterval(seconds))
    }

    static let outdatedWarning: UInt64 = 2002

    static func warnsOutdated(_ json: StrictJSON) -> Bool {
        let warnings = json.optionalField("warnings")?.arrayValue ?? []
        return warnings.contains { warning in
            if (try? warning.optionalField("id")?.uint64("warnings.id")) == outdatedWarning { return true }
            return (try? warning.optionalField("message")?.string("warnings.message"))?.lowercased().contains("out of date") == true
        }
    }

    private func accountReading(_ provider: Provider, address: String, ledger: UInt32, strictLedger: Bool = false) async throws -> AccountReading {
        let result = try await Self.call(transport, provider.baseURL, "account_info", [
            "account": .string(address), "ledger_index": .int(ledger),
        ])
        return try Self.parseAccountInfo(result, address: address, ledger: ledger, strictLedger: strictLedger)
    }

    // MARK: JSON-RPC

    static func call(_ transport: ReaderTransport, _ url: URL, _ method: String, _ params: [String: StrictJSON]) async throws -> StrictJSON {
        let body: StrictJSON = .object(["method": .string(method), "params": .array([.object(params)])])
        let json = try StrictJSON.parse(try await transport.send(.post(url, body)))
        return try json.field("result", method)
    }

    /// Resultado com `status: "error"` vira `providerError` com o nome do erro do
    /// rippled (`actMalformed`, `lgrNotFound`), nunca a mensagem.
    static func checked(_ result: StrictJSON, _ method: String) throws -> StrictJSON {
        if let error = result.optionalField("error") {
            throw ReaderError.providerError(code: ReaderError.sanitized((try? error.string(method + ".error")) ?? "error"))
        }
        return result
    }

    // MARK: Parse

    static func parseLedgerState(serverInfo: StrictJSON, fee: StrictJSON) throws -> XRPLLedgerState {
        let info = try serverInfo.field("info", "server_info")
        if let network = info.optionalField("network_id") {
            guard try network.uint64("server_info.info.network_id") == mainnetNetworkID else { throw ReaderError.wrongNetwork }
        }
        let state = try info.field("server_state", "server_info.info").string("server_info.info.server_state")
        guard healthyStates.contains(state) else { throw ReaderError.implausibleValue(field: "server_info.info.server_state") }
        let validated = try info.field("validated_ledger", "server_info.info")
        let path = "server_info.info.validated_ledger"
        let age = try validated.optionalField("age")?.uint64(path + ".age") ?? 0
        guard age <= maxValidatedAge else { throw ReaderError.implausibleValue(field: path + ".age") }
        let seq = try validated.field("seq", path).uint32(path + ".seq")
        let base = try validated.field("reserve_base_xrp", path).scaledDecimal(path + ".reserve_base_xrp", scale: 6)
        let increment = try validated.field("reserve_inc_xrp", path).scaledDecimal(path + ".reserve_inc_xrp", scale: 6)
        guard !base.isZero, base <= maxReserveBase else { throw ReaderError.implausibleValue(field: path + ".reserve_base_xrp") }
        guard increment <= maxReserveIncrement else { throw ReaderError.implausibleValue(field: path + ".reserve_inc_xrp") }
        let openLedgerFee = try fee.field("drops", "fee").field("open_ledger_fee", "fee.drops").decimalString("fee.drops.open_ledger_fee")
        return XRPLLedgerState(validatedLedgerIndex: seq, reserveBase: base, reserveIncrement: increment, openLedgerFee: openLedgerFee)
    }

    static func parseValidatedLedger(_ result: StrictJSON) throws -> UInt32 {
        guard try result.field("validated", "ledger").bool("ledger.validated") else {
            throw ReaderError.implausibleValue(field: "ledger.validated")
        }
        let index = try result.field("ledger_index", "ledger").uint32("ledger.ledger_index")
        guard index > 0 else { throw ReaderError.implausibleValue(field: "ledger.ledger_index") }
        return index
    }

    /// `account_info` num ledger fixo. `actNotFound` e a conta inexistente naquele ledger;
    /// quando o servidor informa o ledger, tem de ser o pedido. `strictLedger` (I8): sem o ledger informado, nao vale.
    static func parseAccountInfo(_ result: StrictJSON, address: String, ledger: UInt32, strictLedger: Bool = false) throws -> AccountReading {
        if let reported = result.optionalField("ledger_index") {
            guard try reported.uint32("account_info.ledger_index") == ledger else {
                throw ReaderError.responseMismatch(field: "account_info.ledger_index")
            }
        } else if strictLedger {
            throw ReaderError.malformed(field: "account_info.ledger_index")
        }
        if let error = result.optionalField("error") {
            let code = (try? error.string("account_info.error")) ?? "error"
            guard code == "actNotFound" else { throw ReaderError.providerError(code: ReaderError.sanitized(code)) }
            return .notFound
        }
        guard try result.field("validated", "account_info").bool("account_info.validated") else {
            throw ReaderError.implausibleValue(field: "account_info.validated")
        }
        let data = try result.field("account_data", "account_info")
        let path = "account_info.account_data"
        guard try data.field("Account", path).string(path + ".Account") == address else {
            throw ReaderError.responseMismatch(field: path + ".Account")
        }
        return .found(AccountReading.Account(
            sequence: try data.field("Sequence", path).uint32(path + ".Sequence"),
            balance: try data.field("Balance", path).decimalString(path + ".Balance"),
            ownerCount: try data.field("OwnerCount", path).uint32(path + ".OwnerCount"),
            flags: try data.field("Flags", path).uint32(path + ".Flags")
        ))
    }

    /// O `engine_result` provisorio, ou a recusa. O hash que o servidor calculou tem de
    /// ser o local.
    static func parseSubmit(_ result: StrictJSON, expectedID: String) throws -> String {
        let engine = try result.field("engine_result", "submit").string("submit.engine_result")
        if let hash = result.optionalField("tx_json")?.optionalField("hash") {
            guard try hash.string("submit.tx_json.hash").uppercased() == expectedID.uppercased() else {
                throw ReaderError.broadcastMismatch
            }
        }
        if engine == "tesSUCCESS" || engine == "terQUEUED" || engine.hasPrefix("tec") { return engine }
        throw ReaderError.broadcastRejected(rejection(engine), code: ReaderError.sanitized(engine))
    }

    static func rejection(_ engine: String) -> BroadcastRejection {
        switch engine {
        case "tefALREADY": return .alreadyKnown
        case "tefPAST_SEQ": return .nonceTooLow
        case "terPRE_SEQ": return .nonceTooHigh
        case "tefMAX_LEDGER": return .expired
        case "terINSUF_FEE_B": return .insufficientFunds
        case "tefBAD_SIGNATURE", "temBAD_SIGNATURE", "tefBAD_AUTH", "tefBAD_AUTH_MASTER", "temINVALID": return .invalidSignature
        case "temBAD_NETWORK_ID", "telREQUIRES_NETWORK_ID", "telNETWORK_ID_MAKES_TX_NON_CANONICAL": return .wrongNetwork
        default:
            if engine.hasPrefix("telINSUF_FEE") || engine.hasPrefix("telCAN_NOT_QUEUE") || engine == "temBAD_FEE" { return .underpriced }
            return .other
        }
    }

    static func parseTxStatus(_ result: StrictJSON) throws -> TransactionStatus {
        if let error = result.optionalField("error") {
            let code = (try? error.string("tx.error")) ?? "error"
            guard code == "txnNotFound" else { throw ReaderError.providerError(code: ReaderError.sanitized(code)) }
            if try result.optionalField("searched_all")?.bool("tx.searched_all") == true { return .failed(reason: "expired") }
            return .notFound
        }
        guard try result.optionalField("validated")?.bool("tx.validated") == true else { return .pending }
        let meta = try result.field("meta", "tx")
        let code = try meta.field("TransactionResult", "tx.meta").string("tx.meta.TransactionResult")
        let ledger = try result.field("ledger_index", "tx").uint64("tx.ledger_index")
        return code == "tesSUCCESS" ? .confirmed(block: ledger, confirmations: nil) : .failed(reason: code)
    }

    static func parseHistory(_ result: StrictJSON, owner: String) throws -> ActivityPage {
        guard try result.field("account", "account_tx").string("account_tx.account") == owner else {
            throw ReaderError.responseMismatch(field: "account_tx.account")
        }
        var items: [ActivityItem] = []
        var suspicious = SuspiciousSummary()
        let native = Asset.native(.xrpl)
        for (offset, entry) in try result.field("transactions", "account_tx").array("account_tx.transactions").enumerated() {
            let path = "account_tx.transactions[\(offset)]"
            let tx = try entry.field("tx_json", path)
            let hash = try entry.field("hash", path).string(path + ".hash").uppercased()
            let type = try tx.field("TransactionType", path + ".tx_json").string(path + ".tx_json.TransactionType")
            let sender = try tx.field("Account", path + ".tx_json").string(path + ".tx_json.Account")
            let validated = try entry.optionalField("validated")?.bool(path + ".validated") ?? false
            let result = try entry.optionalField("meta")?.field("TransactionResult", path + ".meta").string(path + ".meta.TransactionResult")
            let status: ActivityItem.Status = !validated ? .pending : (result == "tesSUCCESS" ? .confirmed : .failed)
            let date = try rippleDate(tx, entry, path)
            let fee = sender == owner ? try tx.field("Fee", path + ".tx_json").decimalString(path + ".tx_json.Fee") : nil
            let explorer = Chain.xrpl.explorerURL(tx: hash)

            guard type == "Payment" else {
                // Acao da propria conta (linha de confianca, oferta, ajuste). O que outras
                // contas fizeram e so tocou esta (oferta consumida) nao entra.
                if sender == owner {
                    items.append(ActivityItem(
                        id: "xrpl:\(hash)", chainID: "xrpl", direction: .other, asset: native, amount: 0, counterparty: nil,
                        date: date, status: status, fee: fee, hash: hash, explorerURL: explorer
                    ))
                }
                continue
            }
            let destination = try tx.field("Destination", path + ".tx_json").string(path + ".tx_json.Destination")
            let outgoing = sender == owner
            let incoming = destination == owner

            switch XRPLIncomingPayment.read(json: entry.serialized) {
            case .delivered(let delivery):
                guard case .xrp(let drops) = delivery.delivered else {
                    // Token emitido: a lista curada da carteira ainda nao tem nenhum no XRP
                    // Ledger, entao nao ha ativo verificado para mostrar.
                    if incoming, !outgoing { suspicious.unknownAsset += 1 }
                    continue
                }
                if incoming, !outgoing, let suspicion = ActivityRules.judgeIncoming(asset: native, amount: drops) {
                    ActivityRules.count(suspicion, in: &suspicious)
                    continue
                }
                let direction: ActivityItem.Direction = outgoing && incoming ? .other : (outgoing ? .sent : .received)
                items.append(ActivityItem(
                    id: "xrpl:\(hash)", chainID: "xrpl", direction: direction, asset: native, amount: drops,
                    counterparty: outgoing ? destination : sender, date: date, status: status, fee: fee, hash: hash,
                    explorerURL: explorer, isPartialPayment: delivery.isPartialPayment
                ))
            case .failed, .notValidated:
                // Envio do dono que falhou (a taxa foi cobrada) ou ainda sem validacao: o
                // valor entregue e zero ou desconhecido, e nao se mostra o `Amount`.
                guard outgoing else { continue }
                items.append(ActivityItem(
                    id: "xrpl:\(hash)", chainID: "xrpl", direction: .sent, asset: native, amount: 0,
                    counterparty: destination, date: date, status: status == .confirmed ? .failed : status, fee: fee,
                    hash: hash, explorerURL: explorer
                ))
            case .deliveredAmountUnavailable, .notAPayment, .unsupported:
                continue
            }
        }
        return ActivityRules.page(chainID: "xrpl", items: items, suspicious: suspicious)
    }

    /// `tx_json.date` (segundos desde 01/01/2000) ou `close_time_iso`.
    static func rippleDate(_ tx: StrictJSON, _ entry: StrictJSON, _ path: String) throws -> Date {
        if let seconds = tx.optionalField("date") {
            return Date(timeIntervalSince1970: XRPLPlanner.rippleEpoch + TimeInterval(try seconds.uint64(path + ".tx_json.date")))
        }
        return try EVMReader.isoDate(try entry.field("close_time_iso", path).string(path + ".close_time_iso"), path + ".close_time_iso")
    }
}
