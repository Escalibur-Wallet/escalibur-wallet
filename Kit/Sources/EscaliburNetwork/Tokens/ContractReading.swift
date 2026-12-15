import EscaliburChains
import EscaliburCore
import Foundation

/// O cartao "Leitura do contrato" (`ContractRisk`) no detalhe do token, na conferencia de
/// adicionar moeda, na revisao da troca e (como "Contrato de destino") na revisao do envio,
/// montado aqui para o iPhone e o Android dizerem o mesmo, nas mesmas condicoes. A tela so
/// desenha: a marca e o titulo pelo tom, cada achado pelo tom dele, o teste em linhas.
///
/// As regras sao as do topo de `ContractRisk`: nunca "seguro" nem nada que aprove; `info` e
/// `nothingFound` na mesma cara neutra; vermelho so com `high`; a venda testada e dado, com a
/// ressalva no mesmo painel e sempre a vista; erro de leitura nunca vira "nada encontrado"; o pior
/// veredito da sessao nao cai sem explicacao. Pedido do dono (14/12/2026): a unica excecao a cara
/// neutra e o `clear` (marca verde), so com a leitura terminada e nada encontrado, num token da
/// lista ou com a venda testada que passou (`clears`); e a venda nao testada nao aparece mais no
/// cartao (nem painel, nem frase).
public struct ContractReadingCard: Sendable, Equatable, Encodable {
    /// A cara da marca e de cada achado. `neutral` vale para `info`, `nothingFound`, lendo e o
    /// erro de um token da lista. `clear` (pedido do dono, 14/12/2026): a marca verde de "nenhum sinal
    /// de risco", so no cartao (nunca num achado) e so quando `ContractReading.clears` deixa; o mais
    /// leve de todos na ordem (`Comparable`).
    public enum Tone: String, Sendable, Equatable, Encodable, CaseIterable {
        case high, caution, neutral, clear
    }

    public enum Phase: String, Sendable, Equatable, Encodable {
        case reading, done, failed
    }

    public struct Line: Sendable, Equatable, Encodable {
        public let text: String
        public let tone: Tone
        /// O que o leitor de tela diz: o nivel antes do texto ("Grave.", "Atencao.").
        public let spoken: String

        init(text: String, tone: Tone) {
            self.text = text
            self.tone = tone
            switch tone {
            case .high: spoken = kitText("Grave.") + " " + text
            case .caution: spoken = kitText("Atenção") + ". " + text
            case .neutral, .clear: spoken = text
            }
        }
    }

    /// O teste de compra e venda que rodou, como dado: linhas de rotulo e valor sem cor nem peso,
    /// e a ressalva sempre a vista. Venda nao testada nao tem painel (pedido do dono, 14/12/2026).
    public struct SaleTest: Sendable, Equatable, Encodable {
        public struct Row: Sendable, Equatable, Encodable {
            public let label: String
            public let value: String
        }

        public let title: String
        public let detail: String?
        public let rows: [Row]
        /// A primeira frase da ressalva, que a tela poe em semibold.
        public let caveatLead: String?
        public let caveat: String?
        /// Reconhecer o teste.
        public let lines: [String]
    }

    /// Os textos do fluxo de adicionar com risco alto: a acao principal e "Nao adicionar", e
    /// adicionar e a secundaria, depois de uma confirmacao.
    public struct Gate: Sendable, Equatable, Encodable {
        public let decline: String
        public let proceed: String
        public let confirmTitle: String
        public let confirmMessage: String
        public let confirmAction: String
    }

    public let phase: Phase
    public let tone: Tone
    public let title: String
    /// Abaixo do titulo: o limite do `nothingFound` (ou do `clear`), o porque do erro, o "lendo", a
    /// frase de leitura incompleta do cartao sem achado nem painel.
    public let message: String?
    /// Os achados, do mais grave ao mais leve, uma linha simples por achado.
    public let lines: [Line]
    /// Por que o veredito nao caiu: o aviso mais grave de uma leitura anterior nesta sessao.
    public let note: String?
    /// O rotulo pequeno em cima do veredito: "Leitura do contrato", ou "Contrato de destino".
    public let heading: String
    public let saleTest: SaleTest?
    public let retryTitle: String?
    public let gate: Gate?
    /// Risco alto na revisao da troca: o texto da caixa de aceite que a confirmacao passa a pedir.
    public let riskConsent: String?
    /// Na revisao da compra: a venda foi barrada no teste, e a troca nao compra (pedido do dono em 08/12/2026). Sem caixa de
    /// aceite: o texto diz por que, e o Confirmar fica desligado nos dois apps.
    public let refusesTrade: String?

    public var canRetry: Bool { retryTitle != nil }
    /// Risco alto: no adicionar moeda, a acao principal vira "Nao adicionar".
    public var blocksAdding: Bool { tone == .high }
    /// Lendo sem resultado anterior: a marca gira no lugar do glifo. Com um anterior, a marca
    /// fica nele e o indicador gira ao lado.
    public var spinsInMark: Bool { phase == .reading && note == nil }
    /// Lendo sem nada para mostrar: as barras de esqueleto reservam a altura.
    public var showsSkeleton: Bool { phase == .reading && lines.isEmpty }

    /// `forDestination`: o destino de um envio, que nunca bloqueia nada e nao tem tentar de novo.
    init(
        phase: Phase, tone: Tone, title: String, message: String? = nil, lines: [Line] = [], note: String? = nil,
        saleTest: SaleTest? = nil, forDestination: Bool = false, saleBlocked: Bool = false
    ) {
        self.phase = phase
        self.tone = tone
        self.title = title
        self.message = message
        self.lines = lines
        self.note = note
        self.saleTest = saleTest
        heading = forDestination ? kitText("Contrato de destino") : ContractReading.heading
        // "Ler de novo" (pedido do dono, 14/12/2026): a acao pequena do proprio cartao, que diz o que faz. Antes "Tentar de novo".
        retryTitle = phase == .failed && !forDestination ? kitText("Ler de novo") : nil
        gate = tone == .high && !forDestination ? ContractReading.gate : nil
        refusesTrade = saleBlocked && !forDestination
            ? kitText("No teste da carteira, a venda deste token foi barrada. A troca não compra token que não se consegue vender.") : nil
        riskConsent = tone == .high && !forDestination && refusesTrade == nil
            ? kitText("Entendo que a leitura deu risco alto neste token e que posso não conseguir vender.") : nil
    }

    enum Keys: String, CodingKey {
        case phase, tone, title, message, lines, note, heading, saleTest, retryTitle, gate, riskConsent, refusesTrade, canRetry, blocksAdding
        case spinsInMark, showsSkeleton
    }

    public func encode(to encoder: Encoder) throws {
        var out = encoder.container(keyedBy: Keys.self)
        try out.encode(phase, forKey: .phase)
        try out.encode(tone, forKey: .tone)
        try out.encode(title, forKey: .title)
        try out.encodeIfPresent(message, forKey: .message)
        try out.encode(lines, forKey: .lines)
        try out.encodeIfPresent(note, forKey: .note)
        try out.encode(heading, forKey: .heading)
        try out.encodeIfPresent(saleTest, forKey: .saleTest)
        try out.encodeIfPresent(retryTitle, forKey: .retryTitle)
        try out.encodeIfPresent(gate, forKey: .gate)
        try out.encodeIfPresent(riskConsent, forKey: .riskConsent)
        try out.encodeIfPresent(refusesTrade, forKey: .refusesTrade)
        try out.encode(canRetry, forKey: .canRetry)
        try out.encode(blocksAdding, forKey: .blocksAdding)
        try out.encode(spinsInMark, forKey: .spinsInMark)
        try out.encode(showsSkeleton, forKey: .showsSkeleton)
    }
}

/// O pior veredito visto em cada token desde que o app abriu: so na memoria, nunca gravado.
public final class ContractReadingMemory: @unchecked Sendable {
    public static let session = ContractReadingMemory()

    private let lock = NSLock()
    private var worst: [String: ContractRisk] = [:]

    public init() {}

    func worstSeen(_ id: String) -> ContractRisk? { lock.withLock { worst[id] } }

    /// Guarda a leitura nova se ela nao for mais leve que a pior vista. Devolve a pior vista
    /// antes, quando a nova e mais leve: a faixa fica nela, com a explicacao.
    func record(_ id: String, _ risk: ContractRisk) -> ContractRisk? {
        lock.withLock {
            if let previous = worst[id], ContractReading.rank(previous.verdict) > ContractReading.rank(risk.verdict) { return previous }
            worst[id] = risk
            return nil
        }
    }
}

public enum ContractReading {
    /// So EVM e Solana leem contrato neste lote (`TokenInspector.contractRisk`).
    public static func supports(_ asset: Asset) -> Bool {
        guard case .token = asset.kind, let chain = asset.chain else { return false }
        return chain.family == .evm || chain.family == .solana
    }

    public static func listed(_ asset: Asset) -> Bool {
        TokenRegistry.listed(chainID: asset.chainID, kind: asset.kind) != nil
    }

    /// A tela mostra o cartao: a rede le o contrato, ou e um token fora da lista numa rede sem
    /// leitura, que ganha o cartao fixo de `unreadCard`.
    public static func shows(_ asset: Asset) -> Bool { supports(asset) || unreadCard(asset) != nil }

    /// Token fora da lista numa rede em que a carteira nao le contrato (Tron, TON, XRP Ledger,
    /// Stellar, NEAR...): um cartao fixo em Atencao, sem tentar de novo. Antes a tela ficava sem
    /// cartao nenhum, e a falta dele lia como "nada encontrado" (pentest final, C6; decisao de
    /// 24/11/2026: token fora da lista nunca abaixo de cautela). Nil na lista, na moeda nativa e
    /// onde ha leitura.
    public static func unreadCard(_ asset: Asset) -> ContractReadingCard? {
        if case .native = asset.kind { return nil }
        guard asset.origin != nil, !supports(asset), !listed(asset) else { return nil }
        return ContractReadingCard(phase: .done, tone: .caution, title: title(.caution),
                                   message: kitText("Nesta rede a carteira não lê o contrato deste token."))
    }

    /// A faixa enquanto le, com a pior leitura anterior da sessao, se houver.
    public static func reading(_ asset: Asset, memory: ContractReadingMemory = .session) -> ContractReadingCard {
        if let fixed = unreadCard(asset) { return fixed }
        return readingCard(worst: memory.worstSeen(asset.id), listed: listed(asset))
    }

    /// Le o contrato e monta o cartao. Nil: a leitura foi cancelada (a tela saiu). `purchase`: na
    /// revisao da troca, o valor da compra na moeda da rede, para dizer se passa do testado.
    public static func read(
        _ asset: Asset, flaggedBySource: Bool, purchase: BigUInt? = nil, inspector: TokenInspector = .shared,
        memory: ContractReadingMemory = .session
    ) async -> ContractReadingCard? {
        if let fixed = unreadCard(asset) { return fixed }
        let isListed = listed(asset)
        guard let chain = asset.chain else { return failedCard(worst: nil, listed: isListed) }
        do {
            let risk = try await inspector.contractRisk(chain: chain, kind: asset.kind, flaggedBySource: flaggedBySource)
            if Task.isCancelled { return nil }
            let previous = memory.record(asset.id, risk)
            return card(risk, chain: chain, listed: isListed, previous: previous, purchase: purchase)
        } catch {
            if Task.isCancelled || error is CancellationError { return nil }
            return failedCard(worst: memory.worstSeen(asset.id), listed: isListed)
        }
    }

    // MARK: Montagem

    static func rank(_ verdict: ContractRisk.Verdict) -> Int {
        switch verdict {
        case .high: return 3
        case .caution: return 2
        case .info: return 1
        case .nothingFound: return 0
        }
    }

    static func tone(_ level: ContractRisk.Level) -> ContractReadingCard.Tone {
        switch level {
        case .high: return .high
        case .caution: return .caution
        case .info: return .neutral
        }
    }

    /// O tom do veredito. Nunca `clear`: o verde depende do teste da venda, e so o `card` o da (`clears`).
    static func tone(_ verdict: ContractRisk.Verdict) -> ContractReadingCard.Tone {
        switch verdict {
        case .high: return .high
        case .caution: return .caution
        case .info, .nothingFound: return .neutral
        }
    }

    /// O cartao de uma leitura. `previous`: uma leitura anterior da sessao mais grave que esta;
    /// o veredito fica nela, com a explicacao. `purchase`: na troca, a compra na moeda da rede.
    public static func card(
        _ risk: ContractRisk, chain: Chain?, listed: Bool, previous: ContractRisk? = nil, purchase: BigUInt? = nil
    ) -> ContractReadingCard {
        let shown = previous ?? risk
        let note = previous == nil ? nil : kitText("Uma leitura anterior, desde que você abriu o app, achou um aviso mais grave. Ele continua aqui.")
        let test = saleTest(shown, chain: chain, listed: listed, purchase: purchase)
        // Venda nao testada: sem painel e sem a frase "A venda nao foi testada nesta leitura." (pedido do dono, 14/12/2026, no
        // lugar da decisao M1 de 30/11/2026). So apresentacao: o achado continua no `ContractRisk`, e o veredito, o tom, o aceite,
        // o `saleBlocked` e o bloqueio da compra sao os mesmos de antes.
        let lines = lines(shown, listed: listed)
        switch shown.verdict {
        case .nothingFound:
            if clears(risk, listed: listed, previous: previous, test: test, purchase: purchase) {
                // O verde do token da lista vem sem o teste da venda (ali ele nao roda, de proposito): a frase diz esse limite
                // (pentest de 15/12/2026, D10). Com a venda testada que passou, a frase curta de antes.
                let message = risk.sale == nil
                    ? kitText("A leitura confere os sinais conhecidos. Não testa a venda nem é garantia.")
                    : kitText("A leitura confere os sinais conhecidos. Não é garantia.")
                return ContractReadingCard(
                    phase: .done, tone: .clear, title: kitText("Nenhum sinal de risco encontrado"),
                    message: message, lines: lines, note: note, saleTest: test
                )
            }
            return ContractReadingCard(
                phase: .done, tone: .neutral, title: kitText("Nenhum sinal nesta leitura"),
                message: kitText("Ela confere só alguns sinais. Golpes que impedem a venda ou cobram taxa escondida podem não aparecer."),
                lines: lines, note: note, saleTest: test
            )
        default:
            // A venda que reverteu no teste, em token fora da lista: a revisao da compra recusa (a da lista so avisa).
            let blocked = !listed && shown.items.contains { $0.finding.tag == .sellReverted }
            // Sem achado na tela e sem painel (o veredito veio so do que vai para o painel, como a venda nao testada): a frase
            // curta, para o "Atenção" nunca ficar so com o titulo (pedido do dono, 14/12/2026).
            let bare = lines.isEmpty && test == nil ? incomplete : nil
            return ContractReadingCard(phase: .done, tone: tone(shown.verdict), title: title(shown.verdict), message: bare, lines: lines,
                                       note: note, saleTest: test, saleBlocked: blocked)
        }
    }

    /// O cartao verde, `clear` (pedido do dono, 14/12/2026): so quando a leitura terminou nesta chamada (o `card`; nunca o
    /// lendo, o erro nem o cartao fixo de rede sem leitura), sem uma leitura anterior mais grave na tela (`previous`) e com nada
    /// encontrado, e ainda num destes casos:
    /// - token da lista conferida, sem teste de venda (na lista o teste nao roda, de proposito; sem painel, como toda venda
    ///   nao testada). Token fora da lista nunca fica verde por aqui;
    /// - a venda testada que passou (`.sold`, com o painel do resultado a vista), menos quando a compra da troca e maior que o
    ///   valor testado: ai fica o cartao neutro, com a linha "maior que o testado" no painel.
    /// Venda limitada, barrada, nao testada fora da lista, ou qualquer outra, nunca da o verde. Numa leitura de verdade, fora
    /// da lista nunca da `nothingFound` (a venda testada traz a taxa medida; sem teste, `saleNotSimulated`), entao o verde
    /// hoje e o do token da lista.
    static func clears(
        _ risk: ContractRisk, listed: Bool, previous: ContractRisk?, test: ContractReadingCard.SaleTest?, purchase: BigUInt?
    ) -> Bool {
        guard previous == nil, risk.verdict == .nothingFound, risk.items.isEmpty else { return false }
        switch risk.sale {
        case nil: return listed
        case .sold(let sold):
            if let purchase, purchase > sold.testedValue { return false }
            return test != nil
        default: return false
        }
    }

    static func title(_ verdict: ContractRisk.Verdict) -> String {
        switch verdict {
        case .high: return kitText("Risco alto")
        case .caution: return kitText("Atenção")
        case .info: return kitText("Para saber")
        case .nothingFound: return kitText("Nenhum sinal nesta leitura")
        }
    }

    static func testedValue(_ sale: EVMSellOutcome?) -> BigUInt? {
        switch sale {
        case .sold(let test), .sellLimitedInTest(let test): return test.testedValue
        default: return nil
        }
    }

    /// Lendo. Com uma leitura anterior de cautela ou risco alto nesta sessao, o veredito fica
    /// nela, com os achados dela, ate a nova chegar.
    public static func readingCard(worst: ContractRisk?, listed: Bool) -> ContractReadingCard {
        guard let worst, rank(worst.verdict) >= rank(.caution) else {
            return ContractReadingCard(phase: .reading, tone: .neutral, title: kitText("Lendo o contrato"), message: kitText("Leva alguns segundos."))
        }
        return ContractReadingCard(phase: .reading, tone: tone(worst.verdict), title: title(worst.verdict),
                                   message: kitText("Lendo de novo. Leva alguns segundos."), lines: lines(worst, listed: listed), note: previousNote)
    }

    /// A leitura lancou (inclusive por tempo): nunca "nada encontrado". Token fora da lista fica
    /// em cautela (ler menos nunca da nota melhor), e a frase diz isso; com uma leitura anterior
    /// mais grave, no tom dela.
    public static func failedCard(worst: ContractRisk?, listed: Bool) -> ContractReadingCard {
        let title = kitText("Não deu para ler agora")
        let base: ContractReadingCard.Tone = listed ? .neutral : .caution
        let message = listed ? nil : kitText("Sem a leitura, este token fica em Atenção.")
        guard let worst, rank(worst.verdict) >= rank(.caution) else {
            return ContractReadingCard(phase: .failed, tone: base, title: title, message: message)
        }
        return ContractReadingCard(phase: .failed, tone: max(base, tone(worst.verdict)), title: title, message: message,
                                   lines: lines(worst, listed: listed), note: previousNote)
    }

    static var previousNote: String { kitText("Resultado da leitura anterior, desde que você abriu o app.") }
    /// O cartao em cautela ou risco alto sem achado na tela e sem painel (pedido do dono, 14/12/2026): no lugar da antiga
    /// "A venda nao foi testada nesta leitura.", que nao aparece mais.
    static var incomplete: String { kitText("A leitura não conseguiu conferir tudo neste contrato.") }
    public static var heading: String { kitText("Leitura do contrato") }

    static var gate: ContractReadingCard.Gate {
        ContractReadingCard.Gate(
            decline: kitText("Não adicionar"), proceed: kitText("Adicionar mesmo assim"),
            confirmTitle: kitText("Adicionar mesmo assim?"),
            confirmMessage: kitText("A leitura deu risco alto neste contrato. O token vai aparecer na Carteira, em Receber e em Enviar."),
            confirmAction: kitText("Adicionar")
        )
    }

    /// O que nao vira achado na tela: a taxa ate 10% e reconhecer o teste (no painel), a venda por
    /// outro caminho e a venda nao testada (fora da tela desde o pedido do dono de 14/12/2026). O
    /// veredito continua o do `ContractRisk`.
    static let saleTags: Set<ContractRisk.Tag> = [.taxMeasured, .simulationRecognizable, .directSaleUntested, .saleNotSimulated]

    /// Os achados, do mais grave ao mais leve.
    static func lines(_ risk: ContractRisk, listed: Bool) -> [ContractReadingCard.Line] {
        var out: [ContractReadingCard.Line] = []
        for item in risk.items where !saleTags.contains(item.finding.tag) {
            let line = ContractReadingCard.Line(text: text(item.finding, listed: listed), tone: tone(item.level))
            if !out.contains(line) { out.append(line) }
        }
        return out
    }

    /// Os motivos de venda nao testada que a tela nao mostra: todos (pedido do dono, 14/12/2026; antes so "o par tem pouca
    /// liquidez", 30/11/2026, e "a rede nao respondeu direito", 01/12/2026). Sem painel e sem a frase "A venda nao foi testada
    /// nesta leitura.". So apresentacao: o achado continua no `ContractRisk`, e o veredito, a cor, o aceite e o bloqueio sao os
    /// mesmos de antes. `saleRoundBroke` nao e "nao testada": e venda barrada (o `ContractRisk` ja o trata como `sellReverted`),
    /// dita nos achados, tambem sem painel. Sem `default`: motivo novo decide aqui se esconde.
    public static func hidesSaleTestPanel(_ reason: EVMSellUnavailable) -> Bool {
        switch reason {
        case .saleRoundBroke: return false
        case .lowLiquidity, .readFailed, .noRouterOnNetwork, .notTestedOnNetwork, .noKnownPool, .amountTooSmall, .providerUnsupported,
             .providersDisagree, .timedOut, .notRun:
            return true
        }
    }

    /// O painel do teste de compra e venda, so com a venda testada (`.sold` ou `.sellLimitedInTest`). Nil quando a venda foi
    /// barrada (o achado no topo ja diz), quando nao foi testada (`hidesSaleTestPanel`) e quando o teste nao rodou.
    static func saleTest(_ risk: ContractRisk, chain: Chain?, listed: Bool, purchase: BigUInt?) -> ContractReadingCard.SaleTest? {
        let panel = kitText("Teste de compra e venda")
        // Venda nao testada ou barrada: sem painel.
        if risk.findings.contains(where: { $0.tag == .saleNotSimulated }) { return nil }
        let test: EVMSaleTest
        switch risk.sale {
        case .sold(let sold): test = sold
        case .sellLimitedInTest(let limited): test = limited
        default: return nil
        }
        let route = chain?.evmChainID == 56 ? "PancakeSwap V2" : "Uniswap V2"
        let wait = test.secondsBetween < 120 ? "\(max(test.secondsBetween, 1)) s" : "\(test.secondsBetween / 60) min"
        var rows: [ContractReadingCard.SaleTest.Row] = []
        let tested = amount(test.testedValue, chain: chain)
        if let tested { rows.append(.init(label: kitText("Valor testado"), value: tested)) }
        // A compra maior que o testado: a simulacao nao diz nada sobre ela (regra do `ContractRisk`).
        // Compra menor ou igual nao ganha linha, para nao soar como garantia.
        if tested != nil, let purchase, purchase > test.testedValue, let bought = amount(purchase, chain: chain) {
            rows.append(.init(label: kitText("Esta compra"), value: kitText("\(bought), maior que o testado")))
        }
        rows.append(.init(label: kitText("Entre compra e venda"), value: wait))
        rows.append(.init(label: kitText("Taxa na compra"), value: percent(test.buyTaxBps)))
        rows.append(.init(label: kitText("Taxa na venda"), value: test.sellTaxBps.map(percent) ?? kitText("Não deu para medir")))
        var lines: [String] = []
        // "A venda por outro caminho nao foi testada." saiu do painel (pedido do dono, 14/12/2026): venda nao testada nao aparece.
        if test.recognizable { lines.append(kitText("Nesta rede o contrato consegue reconhecer o teste.")) }
        return .init(
            title: panel, detail: kitText("Feito agora pela \(route), com um valor pequeno."), rows: rows,
            caveatLead: kitText("Este teste não garante a sua venda."),
            caveat: kitText("Compras maiores, vendas mais tarde ou por outro caminho podem ser barradas."), lines: lines
        )
    }

    // MARK: Textos

    /// A frase de um achado, em linguagem de leigo. `listed`: token da lista conferida, em que
    /// os poderes sao do emissor e entram como informacao.
    public static func text(_ finding: ContractRisk.Finding, listed: Bool) -> String {
        switch finding {
        case .flaggedBySource: return kitText("A própria fonte da rede marca este token como golpe.")
        case .noCode: return kitText("Este endereço não tem código de contrato.")
        case .delegatedAccount: return kitText("Esta conta é de uma pessoa, e outro contrato age por ela.")
        case .delegatedToken: return kitText("Este endereço é a conta de uma pessoa, não o contrato de um token.")
        case .unsupportedCode: return kitText("O código está num formato que esta leitura não lê.")
        case .missingTokenFunctions: return kitText("Faltam no código funções básicas de um token.")
        case .noRecognizedFunctions: return kitText("Não deu para ler as funções deste contrato.")
        case .selfDestruct: return kitText("O contrato pode se apagar da rede.")
        case .callCode: return kitText("O contrato pode rodar código de outro endereço.")
        case .delegateCall: return kitText("O código deste token chama código de outro endereço.")
        case .upgradeableProxy: return kitText("O código deste token pode ser trocado.")
        case .minimalClone: return kitText("Este contrato é uma cópia de outro contrato.")
        case .implementationMissing: return kitText("Não deu para ler o código até o fim.")
        case .implementationUnconfirmed: return kitText("Não deu para confirmar qual código este contrato roda.")
        case .malformedProxySlot: return kitText("Um campo que aponta para o código do contrato está fora do padrão.")
        case .ownerPower(let power, _): return text(power, listed: listed)
        case .paused, .token2022(.paused): return kitText("O token está pausado agora.")
        case .ownerRenounced: return kitText("O contrato diz que não tem dono; ele pode ter outro controle.")
        case .owner(let owner): return kitText("O contrato tem dono: \(short(owner.checksummed)).")
        case .zeroSupply: return kitText("Não há nenhuma unidade deste token em circulação.")
        case .probeUnread: return kitText("Uma das perguntas ao contrato ficou sem resposta.")
        case .mintAuthority:
            return listed ? kitText("O emissor pode criar mais tokens.") : kitText("Alguém ainda pode criar mais tokens.")
        case .freezeAuthority:
            return listed ? kitText("O emissor pode congelar saldos.") : kitText("Alguém pode congelar o seu saldo.")
        case .transferFeeAuthority:
            return listed ? kitText("O emissor pode mudar a taxa.") : kitText("Alguém pode mudar a taxa de cada envio.")
        case .pauseAuthority:
            return listed ? kitText("O emissor pode pausar o token.") : kitText("Alguém pode pausar o token.")
        case .transferHookAuthority:
            return listed ? kitText("O emissor pode mudar o que acontece em cada envio.") : kitText("Alguém pode mudar o que acontece em cada envio.")
        case .token2022(.transferFee(let basisPoints, _)): return kitText("Cada envio paga \(percent(Int(basisPoints))) de taxa ao emissor.")
        case .token2022(.permanentDelegate):
            return listed ? kitText("O emissor pode tirar tokens de uma carteira.") : kitText("Alguém pode tirar tokens da sua carteira a qualquer hora.")
        case .token2022(.transferHook): return kitText("Cada envio chama outro programa, que pode barrar o envio.")
        case .token2022(.nonTransferable): return kitText("Este token não pode ser enviado nem vendido.")
        case .token2022(.defaultAccountStateFrozen): return kitText("Contas novas deste token começam congeladas.")
        case .token2022(.unknown): return kitText("O token usa um recurso que esta leitura não conhece.")
        case .sellReverted: return kitText("A venda foi barrada no teste.")
        case .buyReverted: return kitText("A compra foi barrada no teste.")
        case .transferTax(_, _, let roundTrip): return kitText("No teste, a compra e a venda juntas perderam \(percent(roundTrip)) em taxas.")
        case .sellOnlyThroughRouter: return kitText("A venda foi barrada no teste por um dos caminhos.")
        case .sellLimitedInTest: return kitText("No teste, só uma venda pequena e mais tarde passou.")
        case .tokenReadBroken: return kitText("O token não informa o saldo direito.")
        case .simulationRecognizable: return kitText("Nesta rede o contrato consegue reconhecer o teste.")
        case .directSaleUntested: return kitText("A venda por outro caminho não foi testada.")
        case .readsBlockData: return kitText("O contrato lê dados do bloco que servem para reconhecer um teste.")
        case .delegateCallWithoutProxy: return kitText("Parte do código que roda está em outro endereço e não foi lida.")
        case .saleNotSimulated(let reason): return text(reason)
        }
    }

    static func text(_ power: EVMOwnerPower, listed: Bool) -> String {
        switch power {
        case .blocklist: return listed ? kitText("O emissor pode bloquear carteiras.") : kitText("O dono pode bloquear a sua carteira de vender.")
        case .freeze: return listed ? kitText("O emissor pode congelar saldos.") : kitText("O dono pode congelar o seu saldo.")
        case .adjustableFee: return listed ? kitText("O emissor pode mudar a taxa.") : kitText("O dono pode mudar a taxa quando quiser.")
        case .sellLimit: return listed ? kitText("O emissor pode limitar transferências.") : kitText("O dono pode limitar quanto você vende.")
        case .tradingSwitch:
            return listed ? kitText("O emissor pode ligar e desligar as transferências.") : kitText("O dono pode ligar e desligar as vendas.")
        case .mint: return listed ? kitText("O emissor pode criar mais tokens.") : kitText("O dono pode criar mais tokens.")
        case .burnOthers: return listed ? kitText("O emissor pode tirar tokens de uma carteira.") : kitText("O dono pode tirar tokens da sua carteira.")
        case .upgrade: return listed ? kitText("O emissor pode trocar o código do token.") : kitText("O dono pode trocar o código do token.")
        case .reclaimOwnership: return kitText("O controle do contrato pode mudar de mãos.")
        }
    }

    /// "Venda nao testada", com o motivo; nunca "falhou".
    static func text(_ reason: EVMSellUnavailable) -> String {
        switch reason {
        case .noRouterOnNetwork: return kitText("Venda não testada: esta rede ainda não tem o teste.")
        case .notTestedOnNetwork: return kitText("Nesta rede a venda não é testada.")
        case .noKnownPool: return kitText("Venda não testada: não achamos um par conhecido para este token.")
        case .lowLiquidity: return kitText("Venda não testada: o par tem pouca liquidez.")
        case .amountTooSmall: return kitText("Venda não testada: o valor ficou pequeno demais para medir a taxa.")
        case .providerUnsupported: return kitText("Venda não testada: os servidores desta rede não fazem o teste.")
        case .providersDisagree: return kitText("Venda não testada: os servidores responderam diferente.")
        case .timedOut: return kitText("Venda não testada: o tempo acabou.")
        case .readFailed: return kitText("Venda não testada: a rede não respondeu direito.")
        case .notRun: return kitText("Venda não testada.")
        // Nao e "nao testada": o `ContractRisk` o leva a `sellReverted`; a mesma frase dele, sem texto novo.
        case .saleRoundBroke: return kitText("A venda foi barrada no teste.")
        }
    }

    /// Pontos-base em porcentagem, com ate duas casas: 0 "0%", 250 "2,5%", 1234 "12,34%".
    static func percent(_ basisPoints: Int) -> String {
        let value = max(basisPoints, 0)
        var fraction = String(format: "%02d", value % 100)
        while fraction.hasSuffix("0") { fraction.removeLast() }
        return NumberStyle.current.decimal(String(value / 100), fraction) + "%"
    }

    /// O valor testado na moeda da rede, com ate quatro casas: "0,0125 ETH". Nil: sem valor.
    static func amount(_ wei: BigUInt, chain: Chain?) -> String? {
        guard let chain, !wei.isZero else { return nil }
        let decimals = chain.nativeDecimals
        let digits = wei.decimalString
        let padded = String(repeating: "0", count: max(0, decimals + 1 - digits.count)) + digits
        let integer = String(padded.dropLast(decimals))
        let tail = padded.suffix(decimals)
        // Ate quatro casas; abaixo de 0,0001, ate a primeira casa que nao e zero.
        let shown = integer == "0" && tail.prefix(4).allSatisfy({ $0 == "0" }) ? (tail.firstIndex { $0 != "0" }.map { tail.distance(from: tail.startIndex, to: $0) + 1 } ?? 4) : 4
        var fraction = String(tail.prefix(shown))
        while fraction.hasSuffix("0") { fraction.removeLast() }
        return NumberStyle.current.decimal(NumberStyle.current.group(integer), fraction) + " " + chain.nativeSymbol
    }

    // MARK: Troca e envio

    /// A compra na moeda da rede, para comparar com o valor testado na simulacao: a propria
    /// quantia quando se vende a moeda da rede; senao, pelos precos dos dois (nil sem preco).
    public static func nativeEquivalent(amount: BigUInt, sell: Asset, chain: Chain, sellPrice: Double?, nativePrice: Double?) -> BigUInt? {
        if case .native = sell.kind, sell.chainID == chain.id { return amount }
        guard let sellPrice, let nativePrice, sellPrice > 0, nativePrice > 0,
              let units = Double(amount.decimalString).map({ $0 / pow(10, Double(sell.decimals)) }) else { return nil }
        let wei = units * sellPrice / nativePrice * pow(10, Double(chain.nativeDecimals))
        guard wei.isFinite, wei >= 0, wei < 1e60 else { return nil }
        return BigUInt(decimal: String(format: "%.0f", wei))
    }

    /// A troca le o contrato do token comprado so quando ele esta fora da lista e a rede tem leitura.
    public static func readsOnTrade(_ buy: Asset) -> Bool { supports(buy) && !listed(buy) }

    /// O destino de um envio que e contrato, so na revisao do envio (`TokenInspector.destinationRisk`).
    /// Nil: cancelada (a tela saiu) ou a rede nao tem leitura.
    public static func readDestination(chain: Chain, address: String, inspector: TokenInspector = .shared) async -> ContractReadingCard? {
        guard chain.family == .evm, let contract = try? EVMAddress(address) else { return nil }
        do {
            let risk = try await inspector.destinationRisk(chain: chain, address: contract)
            if Task.isCancelled { return nil }
            return destinationCard(risk)
        } catch {
            if Task.isCancelled || error is CancellationError { return nil }
            return destinationFailed
        }
    }

    /// O aviso que o envio ja dava, como achado de cautela dentro do cartao (nunca some).
    static var contractDestinationLine: ContractReadingCard.Line {
        .init(text: kitText("O destino é um contrato, não uma carteira comum."), tone: .caution)
    }

    /// As linhas do destino: os graves, o aviso de contrato, e o resto.
    static func destinationLines(_ risk: ContractRisk?) -> [ContractReadingCard.Line] {
        let found = (risk?.items ?? []).map { ContractReadingCard.Line(text: destinationText($0.finding), tone: tone($0.level)) }
        var out = found.filter { $0.tone == .high }
        out.append(contractDestinationLine)
        for line in found where line.tone != .high { out.append(line) }
        var unique: [ContractReadingCard.Line] = []
        for line in out where !unique.contains(line) { unique.append(line) }
        return unique
    }

    /// O destino: os achados junto do aviso de contrato, com piso de cautela (o aviso ja era
    /// ambar). Sem teste de venda e sem aceite; nunca bloqueia.
    public static func destinationCard(_ risk: ContractRisk) -> ContractReadingCard {
        let high = risk.verdict == .high
        return ContractReadingCard(phase: .done, tone: high ? .high : .caution, title: high ? kitText("Risco alto") : kitText("Atenção"),
                                   lines: destinationLines(risk), forDestination: true)
    }

    /// Lendo o destino: a marca gira, e o aviso de contrato ja esta la.
    public static var destinationReading: ContractReadingCard {
        ContractReadingCard(phase: .reading, tone: .caution, title: kitText("Lendo o contrato"), message: kitText("Leva alguns segundos."),
                            lines: destinationLines(nil), forDestination: true)
    }

    /// Erro na leitura do destino: cautela, com o aviso de contrato, sem tentar de novo e sem bloquear.
    public static var destinationFailed: ContractReadingCard {
        ContractReadingCard(phase: .failed, tone: .caution, title: kitText("Não deu para ler agora"), lines: destinationLines(nil), forDestination: true)
    }

    /// A frase de um achado num destino: o que fala de "token" vira "contrato".
    public static func destinationText(_ finding: ContractRisk.Finding) -> String {
        switch finding {
        case .upgradeableProxy: return kitText("O código deste contrato pode ser trocado.")
        case .delegateCall: return kitText("O código deste contrato chama código de outro endereço.")
        case .ownerPower: return kitText("O contrato tem funções que só o dono usa.")
        case .paused: return kitText("O contrato está pausado agora.")
        default: return text(finding, listed: false)
        }
    }

    /// "0x1234...abcd": o comeco e o fim, para a linha caber.
    static func short(_ text: String) -> String {
        guard text.count > 14 else { return text }
        return String(text.prefix(6)) + "\u{2026}" + String(text.suffix(4))
    }
}

extension ContractReadingCard.Tone: Comparable {
    /// Do mais leve ao mais grave; `clear` abaixo de tudo (pedido do dono, 14/12/2026), para um `max` nunca o escolher.
    static var order: [Self] { [.clear, .neutral, .caution, .high] }
    public static func < (lhs: Self, rhs: Self) -> Bool { order.firstIndex(of: lhs)! < order.firstIndex(of: rhs)! }
}
