import EscaliburCore
import Foundation

// A simulacao: a segunda opiniao (docs/seguranca.md 4.9).
//
// A rede roda `eth_simulateV1` com `traceTransfers: true` em dois provedores diferentes,
// com as chamadas exatas do plano: os approves e a troca, a partir da conta do dono.
// Aqui, sem rede, cada resultado e conferido:
//
// - toda chamada termina com sucesso;
// - na troca, sai do dono so o token vendido, e no maximo `amountIn` (a moeda nativa
//   aparece como Transfer do endereco 0xEeee...EEeE, que e como o geth reporta valor);
// - entra no dono pelo menos o garantido do token comprado;
// - nenhum `Approval` do dono alem do approve exato do plano (e do consumo dessa mesma
//   allowance pelo router, que alguns tokens emitem), nenhum `ApprovalForAll`;
// - na Uniswap, a permissao do Permit2 ao router roda entre os approves e a troca, sem
//   tirar nada do dono;
// - na Uniswap e na PancakeSwap, o router nao termina a troca com mais de nenhum ativo do
//   que tinha (`refuseRouterLeftover`): sobra do que o dono mandou ficaria la para quem a
//   tirasse.
//
// Drainers detectam simulacao, entao isto e a segunda camada, nao a unica: a primeira e a
// calldata decodificada e o minimo garantido pelo router.

public struct TradeSimulatedLog: Sendable, Equatable {
    public let address: EVMAddress
    public let topics: [[UInt8]]
    public let data: [UInt8]

    public init(address: EVMAddress, topics: [[UInt8]], data: [UInt8]) {
        self.address = address
        self.topics = topics
        self.data = data
    }
}

public struct TradeSimulatedCall: Sendable, Equatable {
    public let success: Bool
    public let gasUsed: UInt64
    public let logs: [TradeSimulatedLog]
    /// A mensagem de revert, quando o no informa. So para diagnostico.
    public let error: String?
    /// O que a chamada devolveu (`returnData`), quando o no informa. So a sonda da taxa na transferencia le.
    public let returnData: [UInt8]

    public init(success: Bool, gasUsed: UInt64, logs: [TradeSimulatedLog], error: String? = nil, returnData: [UInt8] = []) {
        self.success = success
        self.gasUsed = gasUsed
        self.logs = logs
        self.error = error
        self.returnData = returnData
    }
}

/// A sonda da taxa na transferencia: o token entrega menos do que foi enviado numa transferencia comum?
///
/// A ordem limite da 1inch passa a compra pela FeeTaker (tomador -> FeeTaker -> dono), e a FeeTaker repassa exatamente o
/// valor que o tomador disse ter enviado (FeeTaker.sol, `_postInteraction`: as taxas mais `takingAmount - taxas`). Com um
/// token que cobra taxa em cada transferencia, ela recebe menos do que repassa, o preenchimento reverte, e a ordem fica
/// aberta ate vencer sem executar (conferido em 08/12/2026 com o KISHU na Ethereum: de X enviados chegam 98%, e o repasse
/// de X reverte). A CoW nem aceita o token.
///
/// A sonda simula, sem enviar nada, o caminho de um preenchimento com enderecos sorteados: um detentor (o par do token)
/// manda a um intermediario; o intermediario manda metade a FeeTaker; a FeeTaker manda um quarto adiante. O que chegou
/// em cada salto e lido pelo `balanceOf` do proprio token. So os saltos comuns contam (o primeiro, que sai do par, pode
/// ser tratado pelo token como compra).
public enum TransferFeeProbe {
    /// Perda a partir da qual o token "cobra taxa": 0,1% do enviado (abaixo disso e arredondamento).
    public static let lossBps: UInt64 = 10
    /// O menor valor que a sonda move: abaixo disso o arredondamento pesaria.
    public static let minimumAmount = BigUInt(1_000_000)

    /// As chamadas, na ordem. `amount`: o que o detentor manda (uma fracao pequena do saldo dele).
    public static func calls(token: EVMAddress, holder: EVMAddress, amount: BigUInt, hop: EVMAddress, feeTaker: EVMAddress,
                             receiver: EVMAddress) -> [TradeSimulationRequest.Call] {
        func call(_ from: EVMAddress, _ data: [UInt8]) -> TradeSimulationRequest.Call {
            TradeSimulationRequest.Call(from: from, to: token, value: 0, data: data)
        }
        return [
            call(hop, ERC20.balanceOf(owner: feeTaker)),
            call(hop, ERC20.balanceOf(owner: receiver)),
            call(holder, ERC20.transfer(to: hop, amount: amount)),
            call(hop, ERC20.transfer(to: feeTaker, amount: amount / 2)),
            call(hop, ERC20.balanceOf(owner: feeTaker)),
            call(feeTaker, ERC20.transfer(to: receiver, amount: amount / 4)),
            call(hop, ERC20.balanceOf(owner: receiver)),
        ]
    }

    /// `true`: a transferencia comum perde valor; `false`: chega inteira; `nil`: a simulacao nao serviu (uma chamada
    /// falhou, faltou o retorno), e nada e afirmado.
    public static func losesAmount(_ simulation: TradeSimulation, amount: BigUInt) -> Bool? {
        let calls = simulation.calls
        guard calls.count == 7, calls.prefix(5).allSatisfy(\.success),
              let before = try? ERC20.decodeUInt256(calls[0].returnData), let after = try? ERC20.decodeUInt256(calls[4].returnData),
              let arrived = after.subtractingReportingUnderflow(before)
        else { return nil }
        func lost(_ arrived: BigUInt, of sent: BigUInt) -> Bool {
            arrived * BigUInt(10_000) < sent * BigUInt(10_000 - lossBps)
        }
        if lost(arrived, of: amount / 2) { return true }
        // O salto da FeeTaker ao dono: com taxa so na saida, o dono receberia menos que o minimo da ordem.
        guard calls[5].success, calls[6].success, let start = try? ERC20.decodeUInt256(calls[1].returnData),
              let end = try? ERC20.decodeUInt256(calls[6].returnData), let received = end.subtractingReportingUnderflow(start)
        else { return nil }
        return lost(received, of: amount / 4)
    }
}

/// O que a sonda da taxa mediu num token (`TransferFeeProbe.fees`).
public enum TransferFeeReading: Sendable, Equatable {
    /// Em bps de cada transferencia. `buyBps`: a que o token cobra quando e comprado (a maior entre sair do pool e uma
    /// transferencia comum); `sellBps`: quando e vendido (a maior entre entrar no pool e uma transferencia comum).
    case measured(buyBps: UInt32, sellBps: UInt32)
    /// A transferencia comum ou a entrada no pool reverteu: a venda nao se mede, e a carteira nao compra o token.
    case saleBlocked

    public var fee: TradeTransferFee? {
        guard case .measured(let buy, let sell) = self else { return nil }
        return TradeTransferFee(sellBps: sell, buyBps: buy)
    }
}

extension TransferFeeProbe {
    /// A resposta da sonda da ordem limite (15/12/2026), com o motivo quando ela nao responde. `unavailableOnNetwork` e
    /// `noPair` nao mudam tentando de novo: a rede sem a v2 na carteira (ou sem duas fontes que simulam), e o token sem par
    /// v2 com a moeda embrulhada (ou com tao pouco nele que a sonda nao mede). `unanswered` e o resto (rede que falhou,
    /// fontes que discordam): pode responder na proxima.
    public enum Answer: Sendable, Equatable {
        case loses, intact, unanswered, unavailableOnNetwork, noPair

        /// O de antes, `Bool?`: so o que foi medido.
        public init(_ loses: Bool?) {
            switch loses {
            case true?: self = .loses
            case false?: self = .intact
            case nil: self = .unanswered
            }
        }

        public var loses: Bool? {
            switch self {
            case .loses: return true
            case .intact: return false
            case .unanswered, .unavailableOnNetwork, .noPair: return nil
            }
        }

        /// A sonda nunca vai responder para este token nesta rede (tentar de novo nao muda).
        public var isPermanent: Bool { self == .unavailableOnNetwork || self == .noPair }
    }

    /// A sonda da troca imediata (pedido do dono em 08/12/2026, com o KISHU): o par do token manda `amount` a um endereco
    /// sorteado (a entrada da compra), que manda um oitavo a outro sorteado (transferencia comum) e um oitavo ao par (a
    /// entrada da venda). Cada chegada e lida pelo `balanceOf` do proprio token, antes e depois. Um oitavo deixa a conta
    /// fechar ate 75% de taxa na primeira etapa.
    ///
    /// Depois da primeira transferencia, o `sync()` do par: o token saiu do par sem passar pelo `swap`, e o saldo dele ficou
    /// abaixo da reserva. O token que vende a propria taxa no par quando recebe uma venda (o FLOKI na BNB) revertia ali
    /// com "ds-math-sub-underflow", e a sonda dizia que a venda era barrada (visto ao vivo em 08/12/2026).
    public static func feeCalls(token: EVMAddress, pair: EVMAddress, amount: BigUInt, hop: EVMAddress,
                                receiver: EVMAddress) -> [TradeSimulationRequest.Call] {
        func call(_ from: EVMAddress, _ data: [UInt8]) -> TradeSimulationRequest.Call {
            TradeSimulationRequest.Call(from: from, to: token, value: 0, data: data)
        }
        let part = amount / 8
        return [
            call(hop, ERC20.balanceOf(owner: hop)),
            call(pair, ERC20.transfer(to: hop, amount: amount)),
            TradeSimulationRequest.Call(from: hop, to: pair, value: 0, data: syncSelector),
            call(hop, ERC20.balanceOf(owner: hop)),
            call(hop, ERC20.balanceOf(owner: receiver)),
            call(hop, ERC20.transfer(to: receiver, amount: part)),
            call(hop, ERC20.balanceOf(owner: receiver)),
            call(hop, ERC20.balanceOf(owner: pair)),
            call(hop, ERC20.transfer(to: pair, amount: part)),
            call(hop, ERC20.balanceOf(owner: pair)),
        ]
    }

    /// B6: as chamadas a partir desta (o saldo do destinatario antes da transferencia comum) vao num bloco seguinte.
    public static let secondBlockStart = 4

    /// `sync()` do par v2 (0xfff6cae9): a reserva passa a ser o saldo.
    static let syncSelector: [UInt8] = [0xff, 0xf6, 0xca, 0xe9]

    /// A taxa em bps de uma transferencia de `sent` em que chegou `arrived`, para cima; abaixo de `lossBps`, zero
    /// (arredondamento e o reflexo dos tokens que redistribuem a taxa).
    static func feeBps(sent: BigUInt, arrived: BigUInt) -> UInt32 {
        guard !sent.isZero, arrived < sent else { return 0 }
        let lost = (sent - arrived) * BigUInt(10_000)
        let bps = UInt32(min(((lost + sent - 1) / sent).uint64 ?? 10_000, 10_000))
        return bps < UInt32(lossBps) ? 0 : bps
    }

    /// O que uma fonte mediu. `nil`: a simulacao nao serviu (a primeira transferencia, do par, falhou; faltou retorno).
    public static func fees(_ simulation: TradeSimulation, amount: BigUInt) -> TransferFeeReading? {
        let calls = simulation.calls
        guard calls.count == 10, calls[0].success, calls[1].success, calls[2].success, calls[3].success, calls[4].success,
              calls[7].success
        else { return nil }
        func value(_ index: Int) -> BigUInt? { try? ERC20.decodeUInt256(calls[index].returnData) }
        guard let start = value(0), let landed = value(3), let into = landed.subtractingReportingUnderflow(start) else { return nil }
        guard calls[5].success, calls[8].success else { return .saleBlocked }
        guard calls[6].success, calls[9].success, let before = value(4), let after = value(6), let poolBefore = value(7),
              let poolAfter = value(9), let plain = after.subtractingReportingUnderflow(before),
              let pooled = poolAfter.subtractingReportingUnderflow(poolBefore)
        else { return nil }
        let part = amount / 8
        let out = feeBps(sent: amount, arrived: into)
        let common = feeBps(sent: part, arrived: plain)
        let back = feeBps(sent: part, arrived: pooled)
        return .measured(buyBps: max(out, common), sellBps: max(back, common))
    }

    /// As leituras das fontes: so decide quando duas ou mais dizem o mesmo (ate 1 bp de diferenca, a do arredondamento), e
    /// vale a maior. Uma fonte sozinha, ou duas que discordam, nao decidem (`nil`).
    public static func agreed(_ readings: [TransferFeeReading?]) -> TransferFeeReading? {
        let found = readings.compactMap { $0 }
        guard found.count >= 2, found.count == readings.count else { return nil }
        if found.allSatisfy({ $0 == .saleBlocked }) { return .saleBlocked }
        var buys = [UInt32](), sells = [UInt32]()
        for reading in found {
            guard case .measured(let buy, let sell) = reading else { return nil }
            buys.append(buy)
            sells.append(sell)
        }
        guard let buyHigh = buys.max(), let buyLow = buys.min(), let sellHigh = sells.max(), let sellLow = sells.min(),
              buyHigh - buyLow <= 1, sellHigh - sellLow <= 1 else { return nil }
        return .measured(buyBps: buyHigh, sellBps: sellHigh)
    }
}

/// O que a simulacao entregou ao dono na troca (revisao final de 08/12/2026, A1). Serve a trava de que o minimo da calldata
/// nunca fica mais frouxo que "recebido simulado menos a tolerancia do dono", seja qual for o modelo da taxa do token que o
/// provedor usou.
///
/// Fecho de 08/12/2026 (M1): as fontes tem de fechar entre si (ate `agreementBps`), e vale o MAIOR recebido (a menor perda).
/// Antes valia o menor: uma fonte so, devolvendo o Transfer ao dono 9,9% menor, plantava uma "taxa do token" e rebaixava o
/// alvo do minimo. Agora quem diz menos (ou mais) que a outra nao fecha, e nada e decidido (`nil`, recusa por leitura); e
/// dentro da faixa, inflar so sobe o alvo, o que so pode gerar recusa.
public enum TradeSimulationReceipt {
    /// A diferenca maxima entre o que as fontes dizem que chegou ao dono: 10 bps do maior.
    public static let agreementBps: UInt32 = 10

    /// O que chegou ao dono em cada fonte, na chamada da troca; `nil` quando alguma fonte nao tem a troca executada.
    static func amounts(_ simulations: [TradeSimulation], request: TradeSimulationRequest, quote: ValidatedTradeQuote) -> [BigUInt]? {
        let owner = quote.intent.owner
        let buyToken = quote.intent.buy.contract ?? TradeSimulationCheck.nativePseudoToken
        let probeCalls = request.allowanceProbe ? 1 : 0
        let amounts = simulations.compactMap { simulation -> BigUInt? in
            let index = simulation.calls.count - 1 - probeCalls
            guard index >= 0, simulation.calls[index].success else { return nil }
            return simulation.calls[index].logs.reduce(BigUInt()) { sum, log in
                guard log.address == buyToken, let transfer = TradeSimulationCheck.parseTransfer(log), transfer.to == owner,
                      transfer.from != owner else { return sum }
                return sum + transfer.value
            }
        }
        guard amounts.count == simulations.count, !amounts.isEmpty else { return nil }
        return amounts
    }

    /// O maior recebido de um par de fontes DIFERENTES que fecha (dentro de `agreementBps`). `nil`: uma fonte so, alguma sem
    /// a troca executada, ou nenhum par fechando.
    ///
    /// B1 (revisao final de 08/12/2026): cada fonte simula no "latest" dela, e duas fontes honestas em blocos vizinhos podem
    /// diferir mais de 10 bps num par que anda. Antes TODAS tinham de fechar, e o plano recusava por leitura. Agora vale o par
    /// que fecha, como no gas (`TradeGasAgreement.agreed`), e o leitor pergunta a mais um operador enquanto nenhum par fecha
    /// (`closes`). Uma fonte sozinha continua sem decidir nada: quem diz menos (ou mais) nao fecha com a honesta.
    public static func received(_ simulations: [TradeSimulation], request: TradeSimulationRequest, quote: ValidatedTradeQuote) -> BigUInt? {
        guard let amounts = amounts(simulations, request: request, quote: quote) else { return nil }
        return agreed(amounts, sources: simulations.map(\.source))
    }

    /// Ha um par de fontes diferentes fechando no recebido? O leitor (`TradeStateReader.simulate`) pergunta a mais um
    /// operador enquanto nao ha. Simulacao em que a troca nao executou conta como fechada: quem a recusa e a conferencia.
    public static func closes(_ simulations: [TradeSimulation], request: TradeSimulationRequest, quote: ValidatedTradeQuote) -> Bool {
        guard let amounts = amounts(simulations, request: request, quote: quote) else { return true }
        return agreed(amounts, sources: simulations.map(\.source)) != nil
    }

    /// A regra de fechamento de um par: `maior - menor <= maior x agreementBps / 10.000`. Devolve o maior valor entre os pares
    /// que fecham; com `sources`, so pares de fontes diferentes. `nil` sem par.
    public static func agreed(_ amounts: [BigUInt], sources: [String]? = nil) -> BigUInt? {
        var best: BigUInt?
        for (index, a) in amounts.enumerated() {
            for other in amounts.indices where other > index {
                if let sources, sources.count == amounts.count, sources[index] == sources[other] { continue }
                let b = amounts[other]
                let high = max(a, b), low = min(a, b)
                guard (high - low) * BigUInt(10_000) <= high * BigUInt(agreementBps) else { continue }
                best = max(best ?? 0, high)
            }
        }
        return best
    }

    /// A divisao simulada em sequencia (M2): o recebido de cada perna somado, por fonte, e as somas fechando entre si.
    /// Cada fonte devolve as chamadas de todas as pernas emendadas (`TradeSimulationSequence`).
    public static func receivedInSequence(_ simulations: [TradeSimulation], legs: [TradeSimulationLeg]) -> BigUInt? {
        let total = legs.reduce(0) { $0 + $1.request.calls.count }
        guard Set(simulations.map(\.source)).count >= 2 else { return nil }
        var sums = [BigUInt]()
        for simulation in simulations {
            guard simulation.calls.count == total else { return nil }
            var start = 0
            var sum = BigUInt()
            for leg in legs {
                let end = start + leg.request.calls.count
                let part = TradeSimulation(source: simulation.source, calls: Array(simulation.calls[start..<end]), operators: simulation.operators)
                guard let amount = amounts([part], request: leg.request, quote: leg.quote)?.first else { return nil }
                sum = sum + amount
                start = end
            }
            sums.append(sum)
        }
        return agreed(sums, sources: simulations.map(\.source))
    }

    /// O minimo que a calldata tem de garantir para este recebido: `recebido x (1 - tolerancia do dono)`. Acima do garantido
    /// decodificado por mais que `slackBps`, a calldata esta frouxa demais.
    public static let slackBps: UInt32 = 50

    public static func target(received: BigUInt, intent: TradeIntent) -> BigUInt { intent.minimumOut(forExpected: received) }

    public static func isLoose(guaranteed: BigUInt, target: BigUInt) -> Bool {
        target > guaranteed + guaranteed * BigUInt(slackBps) / BigUInt(10_000)
    }
}

/// O resultado de uma simulacao, de um provedor.
public struct TradeSimulation: Sendable, Equatable {
    /// Qual provedor simulou. Duas simulacoes do mesmo provedor contam como uma.
    public let source: String
    public let calls: [TradeSimulatedCall]
    /// Quantos operadores diferentes simulam nesta rede. Com exatamente dois (Arbitrum, Polygon), nao ha terceiro para
    /// desempatar, e a faixa em que as duas medidas de gas fecham e maior (`TradeSimulationCheck.agreedGas`).
    public let operators: Int

    public init(source: String, calls: [TradeSimulatedCall], operators: Int = 3) {
        self.source = source
        self.calls = calls
        self.operators = operators
    }
}

/// As chamadas que a simulacao tem de reproduzir, na ordem.
public struct TradeSimulationRequest: Sendable, Equatable {
    public struct Call: Sendable, Equatable {
        public let from: EVMAddress
        public let to: EVMAddress
        public let value: BigUInt
        public let data: [UInt8]

        public init(from: EVMAddress, to: EVMAddress, value: BigUInt, data: [UInt8]) {
            self.from = from
            self.to = to
            self.value = value
            self.data = data
        }
    }

    public let calls: [Call]
    /// Valores dos approves, na ordem (vazio se nao ha approve).
    let approvals: [BigUInt]
    /// A permissao do Permit2 ao router, entre os approves e a troca (Uniswap).
    var permit2: EVMPermit2Approval? = nil
    /// A ultima chamada le `allowance(dono, spender)` depois da troca, e a conferencia exige zero.
    var allowanceProbe = false
}

/// Uma perna da troca dividida, com as chamadas que ela vai fazer.
public struct TradeSimulationLeg: Sendable {
    public let quote: ValidatedTradeQuote
    public let request: TradeSimulationRequest

    public init(quote: ValidatedTradeQuote, request: TradeSimulationRequest) {
        self.quote = quote
        self.request = request
    }
}

/// A divisao simulada em sequencia. Cada perna ja passou pela simulacao sozinha, sobre o
/// estado de agora; aqui todas rodam num bloco so, na ordem em que vao executar, e a
/// segunda ve o que a primeira deixou. Dois provedores que cotaram no mesmo pool (a lista de
/// pools e o que a API diz, e a divisao so junta listas disjuntas) contam a mesma liquidez
/// duas vezes: depois da primeira perna, a segunda recebe menos que o garantido dela, e a
/// sequencia recusa antes de qualquer assinatura. Cada fonte devolve as chamadas de todas as
/// pernas emendadas; elas sao cortadas por perna e cada perna passa pela conferencia de sempre.
public enum TradeSimulationSequence {
    public static func calls(_ legs: [TradeSimulationLeg]) -> [TradeSimulationRequest.Call] {
        legs.flatMap(\.request.calls)
    }

    public static func verify(_ simulations: [TradeSimulation], legs: [TradeSimulationLeg]) throws {
        let total = legs.reduce(0) { $0 + $1.request.calls.count }
        var perLeg = [[TradeSimulation]](repeating: [], count: legs.count)
        for simulation in simulations {
            guard simulation.calls.count == total else { throw TradeRefusal.simulationShape }
            var start = 0
            for (index, leg) in legs.enumerated() {
                let end = start + leg.request.calls.count
                perLeg[index].append(TradeSimulation(source: simulation.source, calls: Array(simulation.calls[start..<end]), operators: simulation.operators))
                start = end
            }
        }
        for (index, leg) in legs.enumerated() {
            _ = try TradeSimulationCheck.verify(perLeg[index], request: leg.request, quote: leg.quote)
        }
    }
}

/// A regra das duas medidas de gas da simulacao (`TradeSimulationCheck.agreedGas`), publica para a rede usar a mesma.
public enum TradeGasAgreement {
    public static let bandPercent: UInt64 = 20
    public static let twoOperatorBandPercent: UInt64 = 35

    /// A maior de duas medidas que fecham entre si; `nil` sem par que feche. `operators`: quantos operadores diferentes
    /// simulam na rede (com exatamente dois, a faixa de 35%; senao, 20%).
    public static func agreed(_ measures: [UInt64], operators: Int = 3) -> UInt64? {
        let percent = operators == 2 ? twoOperatorBandPercent : bandPercent
        var best: UInt64?
        for (index, a) in measures.enumerated() {
            for b in measures[(index + 1)...] {
                let low = min(a, b), high = max(a, b)
                // Em 128 bits nao precisa: o gas cabe folgado em 64 mesmo vezes 100 (teto de 30 milhoes por transacao).
                guard low <= UInt64.max / 100, (high - low) <= UInt64.max / 100, (high - low) * 100 <= low * percent else { continue }
                best = max(best ?? 0, high)
            }
        }
        return best
    }
}

enum TradeSimulationCheck {
    /// Os motivos com que os roteadores revertem quando o que chega fica abaixo do minimo: a SmartRouter
    /// da PancakeSwap e a da Uniswap ("Too little received"), os pares v2 ("INSUFFICIENT_OUTPUT_AMOUNT"), a
    /// 1inch ("Return amount is not enough") e o 0x ("TooMuchSlippage").
    static func belowMinimum(_ error: String?) -> Bool {
        guard let text = error?.lowercased() else { return false }
        return ["too little received", "insufficient_output_amount", "insufficient output amount", "return amount is not enough",
                "returnamountisnotenough", "toomuchslippage", "too much slippage", "minreturn"].contains { text.contains($0) }
    }

    static let transferTopic = Hash.keccak256(Array("Transfer(address,address,uint256)".utf8))
    static let approvalTopic = Hash.keccak256(Array("Approval(address,address,uint256)".utf8))
    static let approvalForAllTopic = Hash.keccak256(Array("ApprovalForAll(address,address,bool)".utf8))
    /// O geth reporta valor nativo como Transfer deste endereco (`traceTransfers`).
    static let nativePseudoToken = TradeConstants.eeeeSentinel

    /// A maior de duas medidas de gas que fecham entre si (a maior nao passa de 120% da menor); com mais de um par
    /// fechando, a maior delas. Nil: nenhum par fecha. A mesma regra de `EVMReader.agreedGasEstimate` (pentest final de
    /// 07/12/2026, A7): antes valia a MENOR das fontes, e uma fonte so, dizendo pouco, fazia a transacao sair com gas de
    /// menos e reverter na rede com a taxa cobrada. Quem diz pouco (ou muito) demais nao fecha com a honesta; quem infla
    /// dentro da faixa sobe o limite em no maximo 20%, e os tetos de gas e de taxa do plano continuam.
    ///
    /// `operators`: quantos operadores diferentes simulam na rede. Com exatamente dois nao ha terceiro a perguntar, e duas
    /// medidas honestas que diferem mais de 20% (visto na Arbitrum e na Polygon) deixavam a troca sem plano: ai a faixa e
    /// de 35%. Continua valendo a MAIOR das duas: quem diz pouco nao baixa o limite, e quem infla sobe no maximo 35%, sob
    /// os mesmos tetos de gas e de taxa. Com tres ou mais, os 20%.
    static func agreedGas(_ measures: [UInt64], operators: Int = 3) -> UInt64? {
        TradeGasAgreement.agreed(measures, operators: operators)
    }

    /// O gas medido: de cada approve e da troca, a maior de duas fontes que fecham entre si (`agreedGas`); o plano soma
    /// 20%. Sem duas que fechem numa chamada, a simulacao nao serve (erro de leitura; a rede pergunta a mais um operador
    /// antes de chegar aqui). Exige duas fontes diferentes, todas passando.
    static func verify(
        _ simulations: [TradeSimulation], request: TradeSimulationRequest, quote: ValidatedTradeQuote
    ) throws -> (approvals: [UInt64], permit2: UInt64?, swap: UInt64) {
        let sources = Set(simulations.map(\.source))
        guard sources.count >= 2 else { throw TradeRefusal.simulationUnavailable }
        // A troca que reverteria pelo minimo so e dita assim quando todas as fontes falham nela por isso: um
        // provedor sozinho nao faz a tela pedir mais tolerancia (quarta passada da auditoria de 03/11/2026).
        let swapOffset = request.allowanceProbe ? 2 : 1
        if simulations.allSatisfy({ simulation in
            let index = simulation.calls.count - swapOffset
            return index >= 0 && !simulation.calls[index].success && belowMinimum(simulation.calls[index].error)
        }) {
            // Com a taxa do token ja descontada do minimo, o que falta nao se resolve com tolerancia: o preco ou a taxa mudou.
            if quote.intent.transferFee.map({ !$0.isZero }) == true { throw TradeRefusal.simulationBelowMinimumAfterFee }
            throw TradeRefusal.simulationBelowMinimum(call: request.approvals.count + (request.permit2 == nil ? 0 : 1))
        }
        // Todas as simulacoes vem da mesma rede; na duvida, a faixa estreita.
        let operators = simulations.map(\.operators).max() ?? 3
        var approvalMeasures = [[UInt64]](repeating: [], count: request.approvals.count)
        var permit2Measures = [UInt64]()
        var swapMeasures = [UInt64]()
        for simulation in simulations {
            let (approvals, permit2, swap) = try verify(simulation, request: request, quote: quote)
            for index in approvals.indices { approvalMeasures[index].append(approvals[index]) }
            if let permit2 { permit2Measures.append(permit2) }
            swapMeasures.append(swap)
        }
        let approvalGas = try approvalMeasures.map { measures -> UInt64 in
            guard let gas = agreedGas(measures, operators: operators) else { throw TradeRefusal.simulationUnavailable }
            return gas
        }
        var permit2Gas: UInt64?
        if request.permit2 != nil {
            guard let gas = agreedGas(permit2Measures, operators: operators) else { throw TradeRefusal.simulationUnavailable }
            permit2Gas = gas
        }
        guard let swapGas = agreedGas(swapMeasures, operators: operators) else { throw TradeRefusal.simulationUnavailable }
        return (approvalGas, permit2Gas, swapGas)
    }

    static func verify(
        _ simulation: TradeSimulation, request: TradeSimulationRequest, quote: ValidatedTradeQuote
    ) throws -> (approvals: [UInt64], permit2: UInt64?, swap: UInt64) {
        let intent = quote.intent
        let owner = intent.owner
        let permit2Calls = request.permit2 == nil ? 0 : 1
        let probeCalls = request.allowanceProbe ? 1 : 0
        guard simulation.calls.count == request.approvals.count + permit2Calls + 1 + probeCalls else { throw TradeRefusal.simulationShape }
        for (index, call) in simulation.calls.enumerated() where !call.success {
            throw TradeRefusal.simulationFailed(call: index)
        }

        // Approves: so o Approval exato do plano, nada saindo.
        for (index, expected) in request.approvals.enumerated() {
            for log in simulation.calls[index].logs {
                if let transfer = parseTransfer(log), transfer.from == owner, !transfer.value.isZero {
                    throw TradeRefusal.simulationUnexpectedTransfer(token: log.address)
                }
                if let approval = parseApproval(log), approval.owner == owner {
                    guard log.address == intent.sell.contract, approval.spender == quote.spender, approval.value == expected else {
                        throw TradeRefusal.simulationUnexpectedApproval(token: log.address, spender: approval.spender)
                    }
                }
                try refuseApprovalForAll(log, owner: owner)
            }
        }

        // A permissao do Permit2: nada sai do dono, nenhuma aprovacao de token. O evento do
        // proprio Permit2 tem outra assinatura e nao e um `Approval` de ERC-20.
        var permit2Gas: UInt64?
        if request.permit2 != nil {
            let call = simulation.calls[request.approvals.count]
            for log in call.logs {
                if let transfer = parseTransfer(log), transfer.from == owner, !transfer.value.isZero {
                    throw TradeRefusal.simulationUnexpectedTransfer(token: log.address)
                }
                if let approval = parseApproval(log), approval.owner == owner {
                    throw TradeRefusal.simulationUnexpectedApproval(token: log.address, spender: approval.spender)
                }
                try refuseApprovalForAll(log, owner: owner)
            }
            permit2Gas = call.gasUsed
        }

        // A autorizacao que sobra ao spender depois da troca: zero. A troca que consome o valor inteiro deixa zero; a que
        // puxa menos, ou nao puxa, deixaria a sobra valendo depois (08/12/2026).
        if request.allowanceProbe {
            let probe = simulation.calls[simulation.calls.count - 1]
            guard probe.logs.isEmpty, probe.returnData.count == 32, let left = try? ERC20.decodeUInt256(probe.returnData) else {
                throw TradeRefusal.simulationShape
            }
            guard left.isZero else { throw TradeRefusal.simulationAllowanceLeft(found: left) }
        }

        // A troca.
        let swap = simulation.calls[simulation.calls.count - 1 - probeCalls]
        let sellToken = intent.sell.contract ?? nativePseudoToken
        let buyToken = intent.buy.contract ?? nativePseudoToken
        var spent = BigUInt()
        var received = BigUInt()
        for log in swap.logs {
            try refuseApprovalForAll(log, owner: owner)
            if let approval = parseApproval(log), approval.owner == owner {
                // O consumo da allowance pelo router (tokens OpenZeppelin 4 emitem
                // Approval no transferFrom): mesmo token, mesmo spender, valor que so
                // pode ter descido.
                guard log.address == intent.sell.contract, approval.spender == quote.spender, approval.value <= intent.amountIn else {
                    throw TradeRefusal.simulationUnexpectedApproval(token: log.address, spender: approval.spender)
                }
            }
            guard let transfer = parseTransfer(log) else { continue }
            if transfer.from == owner, transfer.to != owner, !transfer.value.isZero {
                guard log.address == sellToken else { throw TradeRefusal.simulationUnexpectedTransfer(token: log.address) }
                spent = spent + transfer.value
            }
            if transfer.to == owner, transfer.from != owner, log.address == buyToken {
                received = received + transfer.value
            }
        }
        guard spent <= intent.amountIn else { throw TradeRefusal.simulationSpentTooMuch(found: spent, allowed: intent.amountIn) }
        try refuseRouterLeftover(swap.logs, quote: quote)
        guard received >= quote.guaranteedOut else {
            if quote.intent.transferFee.map({ !$0.isZero }) == true { throw TradeRefusal.simulationBelowMinimumAfterFee }
            throw TradeRefusal.simulationReceivedTooLittle(found: received, required: quote.guaranteedOut)
        }
        let approvals = simulation.calls.prefix(request.approvals.count).map(\.gasUsed)
        return (Array(approvals), permit2Gas, swap.gasUsed)
    }

    // MARK: Sobra no router

    /// `Deposit(address indexed dst, uint256 wad)` e `Withdrawal(address indexed src, uint256 wad)` do WETH9 e dos
    /// embrulhados que o copiam (WBNB, WAVAX, WPOL, o WETH das redes OP Stack): la, embrulhar e desembrulhar nao emitem
    /// `Transfer`.
    static let wrapDepositTopic = Hash.keccak256(Array("Deposit(address,uint256)".utf8))
    static let wrapWithdrawalTopic = Hash.keccak256(Array("Withdrawal(address,uint256)".utf8))

    /// O embrulhado da moeda nativa do router local desta cotacao; `nil` para os agregadores, que nao entram na regra (o
    /// contrato deles pode guardar taxa ou sobra de arredondamento por desenho).
    static func localRouterWrappedNative(_ quote: ValidatedTradeQuote) -> EVMAddress? {
        switch quote.provider {
        case .uniswap: return UniswapDeployment.all[quote.router.chainID]?.wrappedNative
        case .pancakeswap: return PancakeDeployment.all[quote.router.chainID]?.wrappedNative
        case .velora, .kyberSwap, .lifi, .de1, .shibaswap: return nil
        }
    }

    /// O Universal Router e o SmartRouter nao guardam nada entre uma troca e outra: tudo o que entra neles numa troca sai
    /// na mesma troca. Num pool que nao absorve o valor inteiro, o router cobra do que recebeu so o que o pool usou; se a
    /// calldata nao devolve a sobra, ela fica no router e o primeiro que passar a leva (pentest final de 07/12/2026). A
    /// calldata da quente devolve a sobra da moeda nativa; esta e a segunda trava, e a unica da fria e da etapa do meio de
    /// uma rota de duas etapas da v3 (o token da ponte passa pelo router): a troca que deixaria sobra nao e assinada.
    ///
    /// A conta e pelos eventos da simulacao: por ativo, o que entra no router nao pode passar do que sai. A moeda nativa
    /// (os `Transfer` do endereco 0xEeee do `traceTransfers`) e o embrulhado contam juntos, porque um vira o outro dentro
    /// do router: `Deposit` soma ao que entrou e `Withdrawal` ao que saiu. O embrulhado que emite `Transfer` de ou para o
    /// endereco zero ao embrulhar (o da Arbitrum) ja esta contado por ele, e ai o `Deposit` ou o `Withdrawal` nao soma de
    /// novo.
    static func refuseRouterLeftover(_ logs: [TradeSimulatedLog], quote: ValidatedTradeQuote) throws {
        guard let wrapped = localRouterWrappedNative(quote) else { return }
        let router = quote.to
        var entered = [EVMAddress: BigUInt]()
        var left = [EVMAddress: BigUInt]()
        var deposited = BigUInt(), withdrawn = BigUInt()
        var minted = false, burned = false
        for log in logs {
            if let transfer = parseTransfer(log) {
                guard transfer.from != transfer.to else { continue }
                if transfer.to == router {
                    entered[log.address] = (entered[log.address] ?? 0) + transfer.value
                    if log.address == wrapped, transfer.from.isZero { minted = true }
                }
                if transfer.from == router {
                    left[log.address] = (left[log.address] ?? 0) + transfer.value
                    if log.address == wrapped, transfer.to.isZero { burned = true }
                }
            } else if log.address == wrapped, log.topics.count == 2, log.data.count == 32, topicAddress(log.topics[1]) == router {
                if log.topics[0] == wrapDepositTopic { deposited = deposited + BigUInt(bigEndian: log.data) }
                if log.topics[0] == wrapWithdrawalTopic { withdrawn = withdrawn + BigUInt(bigEndian: log.data) }
            }
        }
        let native = nativePseudoToken
        let nativeIn = (entered[native] ?? 0) + (entered[wrapped] ?? 0) + (minted ? 0 : deposited)
        let nativeOut = (left[native] ?? 0) + (left[wrapped] ?? 0) + (burned ? 0 : withdrawn)
        guard nativeIn <= nativeOut else { throw TradeRefusal.simulationLeftAtRouter(token: wrapped) }
        for (token, amount) in entered where token != native && token != wrapped {
            guard amount <= left[token] ?? 0 else { throw TradeRefusal.simulationLeftAtRouter(token: token) }
        }
    }

    struct Transfer { let from: EVMAddress; let to: EVMAddress; let value: BigUInt }
    struct Approval { let owner: EVMAddress; let spender: EVMAddress; let value: BigUInt }

    static func topicAddress(_ topic: [UInt8]) -> EVMAddress? {
        guard topic.count == 32, topic.prefix(12).allSatisfy({ $0 == 0 }) else { return nil }
        return EVMAddress(uncheckedBytes: Array(topic.suffix(20)))
    }

    static func parseTransfer(_ log: TradeSimulatedLog) -> Transfer? {
        guard log.topics.count == 3, log.topics[0] == transferTopic, log.data.count == 32,
              let from = topicAddress(log.topics[1]), let to = topicAddress(log.topics[2])
        else { return nil }
        return Transfer(from: from, to: to, value: BigUInt(bigEndian: log.data))
    }

    static func parseApproval(_ log: TradeSimulatedLog) -> Approval? {
        guard log.topics.count == 3, log.topics[0] == approvalTopic, log.data.count == 32,
              let owner = topicAddress(log.topics[1]), let spender = topicAddress(log.topics[2])
        else { return nil }
        return Approval(owner: owner, spender: spender, value: BigUInt(bigEndian: log.data))
    }

    static func refuseApprovalForAll(_ log: TradeSimulatedLog, owner: EVMAddress) throws {
        guard log.topics.count >= 2, log.topics[0] == approvalForAllTopic, topicAddress(log.topics[1]) == owner else { return }
        throw TradeRefusal.simulationUnexpectedApproval(token: log.address, spender: log.topics.count > 2 ? topicAddress(log.topics[2]) ?? .zero : .zero)
    }
}
