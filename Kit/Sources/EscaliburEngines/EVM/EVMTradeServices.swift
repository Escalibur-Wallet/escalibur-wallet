import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

// Os servicos de rede que o motor de troca usa, cada um atras de um protocolo com as
// mesmas assinaturas do tipo real de EscaliburNetwork. Em producao sao os tipos reais;
// nos testes, respostas gravadas. Nenhum deles ve chave, assina ou decide seguranca: o
// que eles devolvem passa pela validacao de EscaliburChains antes de virar plano.

/// O estado da cadeia que a troca e a ordem limite leem (`TradeStateReader`): nonce de
/// duas fontes, baseFee, saldos e allowance (o menor de duas), codigo e pin do router, e
/// a simulacao `eth_simulateV1` em duas fontes.
protocol EVMTradeChainReading: Sendable {
    func network(chain: Chain, owner: EVMAddress, localNextNonce: UInt64?, gasEstimate: UInt64, l1DataFee: BigUInt?,
                 destinationHasCode: Bool) async throws -> EVMNetworkState
    func l1DataFee(chain: Chain, calldataSize: Int) async throws -> BigUInt?
    func token(chain: Chain, token: EVMAddress, owner: EVMAddress, spender: EVMAddress) async throws -> EVMTokenState
    func read(for quote: ValidatedTradeQuote, localNextNonce: UInt64?) async throws -> TradeChainState
    /// As pernas da divisao simuladas em sequencia, num bloco so, em duas fontes.
    func simulateSequence(_ legs: [TradeSimulationLeg]) async throws -> [TradeSimulation]
    func readCoW(intent: CoWLimitOrderIntent, openOrdersSellTotal: BigUInt, localNextNonce: UInt64?) async throws -> CoWChainState
    /// O mesmo, com o total das ordens abertas lido ao mesmo tempo que a rede (09/12/2026). O erro do total vem primeiro.
    func readCoW(intent: CoWLimitOrderIntent, openTotal: @escaping @Sendable () async throws -> BigUInt,
                 localNextNonce: UInt64?) async throws -> CoWChainState
    func readCancellation(chain: Chain, owner: EVMAddress, uid: [UInt8], localNextNonce: UInt64?) async throws -> EVMNetworkState
    /// Quanto da ordem da CoW a cadeia ja liquidou (o maximo depois do cancelamento), o menor de duas fontes.
    func cowFilledAmount(chain: Chain, uid: [UInt8]) async throws -> BigUInt
    /// O tempo do ultimo bloco, o menor de duas fontes.
    func latestBlockTimestamp(chain: Chain) async throws -> UInt64
    /// O tempo do ultimo bloco, o maior de duas fontes que concordam: so a hora do aceite do cancelamento fora da cadeia
    /// (pentest de 15/12/2026, A12).
    func newestBlockTimestamp(chain: Chain) async throws -> UInt64
    /// As leituras da prova do cancelamento da CoW e do "Refazer quando vencer" (os padroes, logo abaixo, recusam).
    func cowFilledAmountStrict(chain: Chain, uid: [UInt8]) async throws -> BigUInt
    func cowCancelBase(chain: Chain, uid: [UInt8]) async throws -> CoWCancelBase
    func cowCancelOutcome(chain: Chain, owner: EVMAddress, uid: [UInt8], transaction: String, base: CoWCancelBase) async throws -> OneInchCancelOutcome
    /// A mesma prova com o bloco definitivo pela politica de antes (`final`): a marca `proved`, o vigia das gemeas e a Cold.
    func cowCancelOutcome(chain: Chain, owner: EVMAddress, uid: [UInt8], transaction: String, base: CoWCancelBase,
                          final: Bool) async throws -> OneInchCancelOutcome
    func latestBlockNumber(chain: Chain) async throws -> UInt64
    /// A prova do cancelamento fora da cadeia da CoW (14/12/2026): o `filledAmount(uid)` num bloco definitivo nas duas fontes,
    /// com tempo de pelo menos `notBefore`; nil, o bloco definitivo ainda e anterior (`TradeStateReader.cowFilledAmountFinal`).
    func cowFilledAmountFinal(chain: Chain, uid: [UInt8], notBefore: UInt64) async throws -> CoWFinalFill?
    /// A transferencia comum do token perde valor (`TradeStateReader.transferLosesAmount`)? `nil`: nada e afirmado.
    func transferLosesAmount(chain: Chain, token: EVMAddress) async throws -> Bool?
    /// O mesmo, com o motivo quando nao responde (`TradeStateReader.transferProbe`, 15/12/2026).
    func transferProbe(chain: Chain, token: EVMAddress) async throws -> TransferFeeProbe.Answer
    /// A taxa que o token cobra em cada transferencia (`TradeStateReader.transferFee`). `nil`: nada medido.
    func transferFee(chain: Chain, token: EVMAddress) async throws -> TransferFeeReading?
    /// So para cotar: baseFee e gorjetas, sem o endereco do dono (`TradeStateReader.quoteFees`).
    func quoteFees(chain: Chain) async throws -> (baseFee: BigUInt, tips: EVMPriorityFees)
    /// So para cotar: a allowance de exibicao, guardada um pouco (`TradeStateReader.quoteAllowance`). O plano le de novo.
    func quoteAllowance(chain: Chain, token: EVMAddress, owner: EVMAddress, spender: EVMAddress) async throws -> BigUInt
    /// A conta transmitiu: o que a cotacao guardou dela deixa de valer.
    func forgetQuoteReadings(owner: EVMAddress) async
    /// Tela Autorizacoes: a allowance de cada par, o maior de duas fontes (`TradeStateReader.allowances`).
    func allowances(chain: Chain, owner: EVMAddress, pairs: [(token: EVMAddress, spender: EVMAddress)]) async throws -> [BigUInt]
    /// Retirar: conta e token para `EVMPlanner.planRevoke` (`TradeStateReader.readRevoke`).
    func readRevoke(chain: Chain, owner: EVMAddress, token: EVMAddress, spender: EVMAddress,
                    localNextNonce: UInt64?, keep: BigUInt) async throws -> (network: EVMNetworkState, token: EVMTokenState)
    /// C3: a volta da autorizacao do livro ao que as ordens abertas usam (`TradeStateReader.readRevoke` com `restore`).
    func readRestore(chain: Chain, owner: EVMAddress, token: EVMAddress, spender: EVMAddress,
                     localNextNonce: UInt64?, keep: BigUInt) async throws -> (network: EVMNetworkState, token: EVMTokenState)
}

extension TradeStateReader: EVMTradeChainReading {
    func readRestore(chain: Chain, owner: EVMAddress, token: EVMAddress, spender: EVMAddress,
                     localNextNonce: UInt64?, keep: BigUInt) async throws -> (network: EVMNetworkState, token: EVMTokenState) {
        try await readRevoke(chain: chain, owner: owner, token: token, spender: spender, localNextNonce: localNextNonce, keep: keep, restore: true)
    }
}

/// As leituras da prova do cancelamento da CoW e do "Refazer quando vencer" (pentest final de 07/12/2026). Separadas com um
/// padrao que recusa: o leitor que nao as tem (os testes com respostas gravadas) nunca prova nada.
extension EVMTradeChainReading {
    /// O padrao dos leitores de teste: o total primeiro, depois a leitura de sempre.
    func readCoW(intent: CoWLimitOrderIntent, openTotal: @escaping @Sendable () async throws -> BigUInt,
                 localNextNonce: UInt64?) async throws -> CoWChainState {
        try await readCoW(intent: intent, openOrdersSellTotal: try await openTotal(), localNextNonce: localNextNonce)
    }

    /// Os padroes dos leitores de teste: uma allowance por par, pela leitura do token, e a conta com o gas de um approve.
    func allowances(chain: Chain, owner: EVMAddress, pairs: [(token: EVMAddress, spender: EVMAddress)]) async throws -> [BigUInt] {
        var out = [BigUInt]()
        for pair in pairs { out.append(try await token(chain: chain, token: pair.token, owner: owner, spender: pair.spender).allowance ?? 0) }
        return out
    }

    func readRevoke(chain: Chain, owner: EVMAddress, token: EVMAddress, spender: EVMAddress,
                    localNextNonce: UInt64?, keep: BigUInt) async throws -> (network: EVMNetworkState, token: EVMTokenState) {
        let l1 = try await l1DataFee(chain: chain, calldataSize: ERC20.approve(spender: spender, amount: keep).count)
        let state = try await network(chain: chain, owner: owner, localNextNonce: localNextNonce, gasEstimate: 60_000, l1DataFee: l1,
                                      destinationHasCode: true)
        return (state, try await self.token(chain: chain, token: token, owner: owner, spender: spender))
    }

    func readRestore(chain: Chain, owner: EVMAddress, token: EVMAddress, spender: EVMAddress,
                     localNextNonce: UInt64?, keep: BigUInt) async throws -> (network: EVMNetworkState, token: EVMTokenState) {
        try await readRevoke(chain: chain, owner: owner, token: token, spender: spender, localNextNonce: localNextNonce, keep: keep)
    }

    /// Os padroes dos leitores sem as leituras de cotacao (os testes com respostas gravadas): o caminho de sempre.
    func quoteFees(chain: Chain) async throws -> (baseFee: BigUInt, tips: EVMPriorityFees) {
        let state = try await network(chain: chain, owner: EVMAddress.zero, localNextNonce: nil, gasEstimate: 21_000, l1DataFee: nil,
                                      destinationHasCode: true)
        return (state.baseFeePerGas, state.priorityFees)
    }

    func quoteAllowance(chain: Chain, token: EVMAddress, owner: EVMAddress, spender: EVMAddress) async throws -> BigUInt {
        try await self.token(chain: chain, token: token, owner: owner, spender: spender).allowance ?? 0
    }

    func forgetQuoteReadings(owner: EVMAddress) async {}

    /// O `filledAmount(uid)` estrito (as duas fontes iguais). O padrao: o de sempre.
    func cowFilledAmountStrict(chain: Chain, uid: [UInt8]) async throws -> BigUInt {
        try await cowFilledAmount(chain: chain, uid: uid)
    }

    /// A base do cancelamento da CoW. Sem ela, o cancelamento sai do mesmo jeito, e a etapa 2 da edicao recusa.
    func cowCancelBase(chain: Chain, uid: [UInt8]) async throws -> CoWCancelBase {
        throw TradeStateError.badResponse("base do cancelamento")
    }

    /// Sem a prova, erro: quem chama nunca trata o maximo como "cancelada sem executar".
    func cowCancelOutcome(chain: Chain, owner: EVMAddress, uid: [UInt8], transaction: String, base: CoWCancelBase) async throws -> OneInchCancelOutcome {
        throw TradeStateError.badResponse("cancelamento da CoW")
    }

    /// O padrao dos leitores de teste: a mesma resposta da prova de sempre (o leitor de verdade le com a politica pedida).
    func cowCancelOutcome(chain: Chain, owner: EVMAddress, uid: [UInt8], transaction: String, base: CoWCancelBase,
                          final: Bool) async throws -> OneInchCancelOutcome {
        try await cowCancelOutcome(chain: chain, owner: owner, uid: uid, transaction: transaction, base: base)
    }

    /// O padrao dos leitores de teste: o tempo de sempre (uma fonte so, nos testes).
    func newestBlockTimestamp(chain: Chain) async throws -> UInt64 {
        try await latestBlockTimestamp(chain: chain)
    }

    /// O ultimo bloco, o menor de duas fontes.
    func latestBlockNumber(chain: Chain) async throws -> UInt64 {
        throw TradeStateError.badResponse("eth_blockNumber")
    }

    /// Sem a leitura do bloco definitivo, erro: o cancelamento fora da cadeia nunca se prova sem ela.
    func cowFilledAmountFinal(chain: Chain, uid: [UInt8], notBefore: UInt64) async throws -> CoWFinalFill? {
        throw TradeStateError.badResponse("bloco definitivo")
    }

    /// Sem a sonda (os testes com respostas gravadas), nada e afirmado.
    func transferLosesAmount(chain: Chain, token: EVMAddress) async throws -> Bool? { nil }

    /// Os leitores que so tem a resposta em `Bool?` (os testes): sem resposta e `unanswered`, nunca um motivo permanente.
    func transferProbe(chain: Chain, token: EVMAddress) async throws -> TransferFeeProbe.Answer {
        TransferFeeProbe.Answer(try await transferLosesAmount(chain: chain, token: token))
    }

    /// Sem a sonda da taxa (os testes com respostas gravadas), nada e medido.
    func transferFee(chain: Chain, token: EVMAddress) async throws -> TransferFeeReading? { nil }
}

/// A API da CoW (`CoWClient`): cotacao da troca imediata, registro do appData, envio da
/// ordem assinada (com o UID conferido), andamento de uma ordem, soma das ordens abertas
/// e cancelamento fora da cadeia.
protocol EVMCoWService: Sendable {
    func quote(sellToken: EVMAddress, buyToken: EVMAddress, sellAmount: BigUInt, owner: EVMAddress, chain: Chain,
               appData: CoWAppData) async throws -> CoWQuote
    func order(uid: [UInt8], chain: Chain, expected: CoWOrder?) async throws -> CoWOrderStatus
    func registerAppData(_ appData: CoWAppData, chain: Chain) async throws
    func submit(_ plan: CoWLimitOrderPlan, signature: SignedTransaction) async throws -> [UInt8]
    func openSellTotal(owner: EVMAddress, sellToken: EVMAddress, chain: Chain) async throws -> BigUInt
    func openOrders(owner: EVMAddress, chain: Chain) async throws -> [CoWOrderStatus]
    func cancel(uids: [[UInt8]], chain: Chain, owner: EVMAddress, signature: SignedTransaction) async throws
    /// A CoW negocia o par? Por uma cotacao publica, com endereco sorteado (`CoWClient.pairSupport`).
    func pairSupport(sellToken: EVMAddress, buyToken: EVMAddress, sellAmount: BigUInt, from: EVMAddress, chain: Chain) async -> CoWPairSupport
    /// O livro nao tem a ordem (404)? `nil`: sem resposta que sirva (`CoWClient.orderAbsent`).
    func orderAbsent(uid: [UInt8], chain: Chain) async -> Bool?
}

extension EVMCoWService {
    func orderAbsent(uid: [UInt8], chain: Chain) async -> Bool? { nil }

    /// O padrao (os testes com respostas gravadas): sem resposta, e nada e bloqueado.
    func pairSupport(sellToken: EVMAddress, buyToken: EVMAddress, sellAmount: BigUInt, from: EVMAddress, chain: Chain) async -> CoWPairSupport {
        .unknown
    }
}

extension CoWClient: EVMCoWService {}

/// O que os livros disseram de cada par nos ultimos minutos (`EVMTradeEngine.limitOrderSupport`): a tela pergunta ao
/// escolher o par e o motor pergunta de novo ao montar, e a segunda nao precisa ir a rede. A consulta sem resposta nao e
/// guardada.
/// A taxa medida de cada token fora da lista, por rede e contrato, guardada na sessao (`EVMTradeEngine.transferFee`): a
/// cotacao a cada 15 s nao refaz a sonda. O plano mede de novo e guarda o que mediu (vale a do plano).
actor TransferFeeCache {
    static let lifetime: TimeInterval = 30 * 60
    private var entries = [String: (reading: TransferFeeReading, at: Date)]()

    func value(_ key: String, now: Date = .now) -> TransferFeeReading? {
        guard let entry = entries[key], now.timeIntervalSince(entry.at) < Self.lifetime, now >= entry.at else { return nil }
        return entry.reading
    }

    func store(_ reading: TransferFeeReading, key: String, now: Date = .now) {
        entries[key] = (reading, now)
    }

    func remove(_ key: String) {
        entries[key] = nil
    }
}

actor LimitSupportCache {
    static let lifetime: TimeInterval = 5 * 60
    private var entries = [String: (support: LimitOrderPairSupport, at: Date)]()

    func value(_ key: String, now: Date = .now) -> LimitOrderPairSupport? {
        guard let entry = entries[key], now.timeIntervalSince(entry.at) < Self.lifetime, now >= entry.at else { return nil }
        return entry.support
    }

    func store(_ support: LimitOrderPairSupport, key: String, now: Date = .now) {
        entries[key] = (support, now)
    }
}

/// O livro da 1inch direto na api.1inch.com (`OneInchClient`, sem relay): envio da ordem assinada e as ordens do dono,
/// cada uma refeita e conferida no aparelho.
protocol EVMOneInchService: Sendable {
    /// Pentest de 15/12/2026, F2: `stillSameSession` conferido logo depois da vez da 1inch, antes do POST (`OneInchClient.submit`).
    func submit(_ plan: OneInchLimitOrderPlan, signature: SignedTransaction, owner: EVMAddress,
                stillSameSession: (@Sendable () async -> Bool)?) async throws
    func openOrders(owner: EVMAddress, chain: Chain) async throws -> OneInchOrderList
    func orders(owner: EVMAddress, chain: Chain, statuses: String) async throws -> OneInchOrderList
    func order(hash: [UInt8], owner: EVMAddress, chain: Chain) async throws -> OneInchListedOrder?
    /// Os termos da taxa do par (`/fee-info`), conferidos contra as constantes compiladas.
    func feeTerms(chain: Chain, makerAsset: EVMAddress, takerAsset: EVMAddress, makingAmount: BigUInt, takingAmount: BigUInt) async throws -> OneInchFeeTerms
}

extension OneInchClient: EVMOneInchService {}

/// O que o lado da 1inch le da rede (`TradeStateReader`).
protocol EVMOneInchChainReading: Sendable {
    func readOneInch(intent: CoWLimitOrderIntent, openSellTotal: BigUInt, fee: OneInchFeeTerms, localNextNonce: UInt64?,
                     excludingSlots: Set<UInt64>) async throws -> OneInchChainState
    /// O lado da 1inch com o token da mesma leitura (`OneInchSideReading`); `account`: a conta tambem (so na 1inch). Nas
    /// duas, a conta vem da leitura da CoW (09/12/2026).
    func readOneInchSide(intent: CoWLimitOrderIntent, openSellTotal: BigUInt, fee: OneInchFeeTerms, localNextNonce: UInt64?,
                         excludingSlots: Set<UInt64>, account: Bool) async throws -> OneInchSideReading
    /// Nas duas: o lado da 1inch e a leitura da CoW (`cowReader`) ao mesmo tempo, o lado da 1inch esperado primeiro. O leitor de
    /// verdade le a conta uma vez para os dois (`TradeStateReader.readDualLimit`; no app, `cowReader` e ele mesmo).
    func readDualLimit(intent: CoWLimitOrderIntent, cowOpenTotal: @escaping @Sendable () async throws -> BigUInt, oneInchOpenSellTotal: BigUInt,
                       fee: OneInchFeeTerms, localNextNonce: UInt64?, excludingSlots: Set<UInt64>,
                       cowReader: any EVMTradeChainReading) async throws -> (cow: CoWChainState, oneInch: OneInchSideReading)
    func readOneInchCancellation(chain: Chain, owner: EVMAddress, call: [UInt8], localNextNonce: UInt64?) async throws -> EVMNetworkState
    func oneInchSlotWord(chain: Chain, owner: EVMAddress, slot: UInt64) async throws -> BigUInt
    /// O saldo e a autorizacao a `spender`, pelo maior de duas fontes (o "sem saldo para executar agora" da lista).
    func tokenFunding(chain: Chain, token: EVMAddress, owner: EVMAddress, spender: EVMAddress) async throws -> (balance: BigUInt, allowance: BigUInt)
    /// O que houve com a ordem quando o cancelamento do dono (`transaction`) entrou na rede: a prova contra a corrida em que
    /// a ordem executa logo antes do cancelamento, dos `OrderFilled` desde a base ate o bloco dele, com o bloco definitivo
    /// (as duas fontes concordando; senao, erro).
    func oneInchCancelOutcome(chain: Chain, owner: EVMAddress, orderHash: [UInt8], transaction: String,
                              base: OneInchCancelBase) async throws -> OneInchCancelOutcome
    /// A mesma prova com o bloco definitivo pela politica de antes (`final`): a marca `proved` e o vigia das gemeas (F3).
    func oneInchCancelOutcome(chain: Chain, owner: EVMAddress, orderHash: [UInt8], transaction: String,
                              base: OneInchCancelBase, final: Bool) async throws -> OneInchCancelOutcome
    /// A base do cancelamento: o bloco, fixado pelo hash, em que as duas fontes leram a faixa de cada ordem aberta.
    func oneInchCancelBase(chain: Chain, owner: EVMAddress, slots: [UInt64]) async throws -> OneInchCancelBase
    /// A faixa estrita (as duas fontes iguais; senao, erro) e a busca do `OrderFilled` de uma ordem numa faixa de blocos.
    func oneInchSlotWordStrict(chain: Chain, owner: EVMAddress, slot: UInt64) async throws -> BigUInt
    func oneInchFilled(chain: Chain, orderHash: [UInt8], from: UInt64, to: UInt64) async throws -> Bool
}

extension TradeStateReader: EVMOneInchChainReading {
    func readDualLimit(intent: CoWLimitOrderIntent, cowOpenTotal: @escaping @Sendable () async throws -> BigUInt, oneInchOpenSellTotal: BigUInt,
                       fee: OneInchFeeTerms, localNextNonce: UInt64?, excludingSlots: Set<UInt64>,
                       cowReader: any EVMTradeChainReading) async throws -> (cow: CoWChainState, oneInch: OneInchSideReading) {
        try await readDualLimit(intent: intent, cowOpenTotal: cowOpenTotal, oneInchOpenSellTotal: oneInchOpenSellTotal,
                                localNextNonce: localNextNonce, excludingSlots: excludingSlots)
    }

    func readOneInchSide(intent: CoWLimitOrderIntent, openSellTotal: BigUInt, fee: OneInchFeeTerms, localNextNonce: UInt64?,
                         excludingSlots: Set<UInt64>, account: Bool) async throws -> OneInchSideReading {
        try await readOneInchSide(intent: intent, openSellTotal: openSellTotal, localNextNonce: localNextNonce, excludingSlots: excludingSlots,
                                  account: account)
    }
}

extension EVMOneInchChainReading {
    /// O padrao dos leitores de teste: os dois lados ao mesmo tempo, cada um pelo seu leitor, o da 1inch esperado primeiro.
    func readDualLimit(intent: CoWLimitOrderIntent, cowOpenTotal: @escaping @Sendable () async throws -> BigUInt, oneInchOpenSellTotal: BigUInt,
                       fee: OneInchFeeTerms, localNextNonce: UInt64?, excludingSlots: Set<UInt64>,
                       cowReader: any EVMTradeChainReading) async throws -> (cow: CoWChainState, oneInch: OneInchSideReading) {
        async let one = readOneInchSide(intent: intent, openSellTotal: oneInchOpenSellTotal, fee: fee, localNextNonce: localNextNonce,
                                        excludingSlots: excludingSlots, account: false)
        async let cow = cowReader.readCoW(intent: intent, openTotal: cowOpenTotal, localNextNonce: localNextNonce)
        let side = try await one
        return (try await cow, side)
    }

    /// O padrao dos leitores de teste: a leitura de sempre, sem o token (o motor le o token a parte, como antes).
    func readOneInchSide(intent: CoWLimitOrderIntent, openSellTotal: BigUInt, fee: OneInchFeeTerms, localNextNonce: UInt64?,
                         excludingSlots: Set<UInt64>, account: Bool) async throws -> OneInchSideReading {
        let state = try await readOneInch(intent: intent, openSellTotal: openSellTotal, fee: fee, localNextNonce: localNextNonce,
                                          excludingSlots: excludingSlots)
        return OneInchSideReading(allowance: state.allowance, slot: state.slot, slotWord: state.slotWord, gasEstimate: state.network.gasEstimate,
                                  l1DataFee: state.network.l1DataFee, routerHasCode: state.network.destinationHasCode,
                                  network: account ? state.network : nil, token: nil)
    }

    /// Sem a prova, erro: quem chama nunca trata a palavra 3 como cancelada.
    func oneInchCancelOutcome(chain: Chain, owner: EVMAddress, orderHash: [UInt8], transaction: String,
                              base: OneInchCancelBase) async throws -> OneInchCancelOutcome {
        throw TradeStateError.badResponse("cancelamento da 1inch")
    }

    /// O padrao dos leitores de teste: a mesma resposta da prova de sempre.
    func oneInchCancelOutcome(chain: Chain, owner: EVMAddress, orderHash: [UInt8], transaction: String,
                              base: OneInchCancelBase, final: Bool) async throws -> OneInchCancelOutcome {
        try await oneInchCancelOutcome(chain: chain, owner: owner, orderHash: orderHash, transaction: transaction, base: base)
    }

    /// Sem a base, o cancelamento sai sem ela (`planOneInchCancel`), e renovar fica indisponivel para a ordem.
    func oneInchCancelBase(chain: Chain, owner: EVMAddress, slots: [UInt64]) async throws -> OneInchCancelBase {
        throw TradeStateError.badResponse("base do cancelamento")
    }

    /// A faixa estrita (as duas fontes iguais). O padrao: a de sempre.
    func oneInchSlotWordStrict(chain: Chain, owner: EVMAddress, slot: UInt64) async throws -> BigUInt {
        try await oneInchSlotWord(chain: chain, owner: owner, slot: slot)
    }

    /// Algum `OrderFilled` desta ordem na faixa de blocos, as duas fontes concordando. Sem a busca, erro: nada e afirmado.
    func oneInchFilled(chain: Chain, orderHash: [UInt8], from: UInt64, to: UInt64) async throws -> Bool {
        throw TradeStateError.badResponse("execucoes")
    }
}

/// Onde este processo viu cada ordem da 1inch aberta pela ultima vez (o bloco), na memoria: a busca do `OrderFilled` de uma
/// faixa que fechou so com o bit 0 comeca dali, e nao do comeco da rede (pentest final de 07/12/2026). O bit so liga: aberta
/// numa leitura feita depois do bloco B quer dizer aberta em B. Nunca vai a disco; ao fechar o app, a busca seguinte le so a
/// janela recente (`EVMTradeEngine.fillSearchWindow`).
final class OneInchFillMemory: @unchecked Sendable {
    static let shared = OneInchFillMemory()

    private let lock = NSLock()
    private var seen: [String: UInt64] = [:]

    private static func key(_ chain: Chain, _ owner: EVMAddress, _ slot: UInt64) -> String { "\(chain.id)|\(owner)|\(slot)" }

    /// A ordem aberta numa leitura feita depois do bloco `block`, ou a busca que leu ate ele sem achar: so cresce.
    func note(chain: Chain, owner: EVMAddress, slot: UInt64, block: UInt64) {
        lock.withLock {
            let key = Self.key(chain, owner, slot)
            if seen.count > 4_096 { seen.removeAll() }
            seen[key] = max(seen[key] ?? 0, block)
        }
    }

    func block(chain: Chain, owner: EVMAddress, slot: UInt64) -> UInt64? {
        lock.withLock { seen[Self.key(chain, owner, slot)] }
    }

    /// O mais longe que a busca volta de um ponto de partida antigo (o mesmo teto da prova do cancelamento).
    static let maxSpan: UInt64 = 100_000
    private var done = Set<String>()

    /// A busca desta ordem ja leu ate o ultimo bloco sem achar: nao volta neste processo.
    func noteSearched(chain: Chain, owner: EVMAddress, slot: UInt64) {
        lock.withLock {
            if done.count > 4_096 { done.removeAll() }
            done.insert(Self.key(chain, owner, slot))
        }
    }

    func searched(chain: Chain, owner: EVMAddress, slot: UInt64) -> Bool {
        lock.withLock { done.contains(Self.key(chain, owner, slot)) }
    }

    /// Ao apagar tudo.
    func forgetAll() {
        lock.withLock {
            seen = [:]
            done = []
        }
    }
}

/// As ordens da 1inch e as duplas entre o plano e o envio, como o registro da CoW.
actor EVMPendingOneInchOrders {
    static let shared = EVMPendingOneInchOrders()

    struct Entry {
        /// Nas duas: o plano da CoW e o da 1inch (as gemeas). So na 1inch: so o da 1inch.
        let cow: CoWLimitOrderPlan?
        let oneInch: OneInchLimitOrderPlan
        /// So na 1inch, como gemea criada depois de uma ordem que ja esta na CoW (`LimitOrderRequest.twinOf`): o UID dela, para
        /// o registro da ordem e o das gemeas. Nunca junto com `cow`.
        var existingCoWUID: [UInt8]? = nil
        let storedAt: Date
        var prerequisitesSent = false
        var prerequisitesDone = false
        var cowSent = false
        var cowDone = false
        /// A ordem assinada ja saiu (ou pode ter saido) para a 1inch: fica ate o prazo dela, para o "Enviar de novo" mandar a
        /// mesma ordem e o cancelamento na cadeia nao depender de a 1inch lista-la.
        var oneInchSent = false
        /// Auditoria de 17/12/2026, H2: o envio do lote estende a vida do plano ainda nao enviado ate o fim do envio dele
        /// (`keep`). So dado publico (a ordem, o hash, o UID); nada de chave nem de assinatura.
        var keptUntil: Date? = nil

        func alive(_ now: Date) -> Bool {
            let validTo = TimeInterval(OneInchProtocol.expiration(ofTraits: oneInch.order.makerTraits))
            // H2: a CoW das duas ja enviada tambem segura a entrada (antes, so a transacao de antes e a 1inch).
            if prerequisitesSent || oneInchSent || cowSent { return now.timeIntervalSince1970 < validTo }
            if let keptUntil, now < keptUntil, now.timeIntervalSince1970 < validTo { return true }
            return now.timeIntervalSince(storedAt) < EVMPendingLimitOrders.lifetime
        }
    }

    private var plans: [UUID: Entry] = [:]
    /// H2: os planos que sairam com resposta certa (`finish`), por 24 h: a entrada que falta e nao esta aqui nunca mandou nada.
    private var finishedAt: [UUID: Date] = [:]
    /// Auditoria 3 de 17/12/2026, M-A: os planos que mandaram alguma coisa (a transacao de antes, a CoW das duas, a 1inch),
    /// guardados ate 24 h depois do validTo da ordem (`sentUntil`): a entrada que venceu depois de um envio nunca e lida como
    /// "nada saiu". So o id e a hora, na memoria.
    private var sentUntil: [UUID: Date] = [:]

    /// M-A: o plano mandou alguma coisa e a marca ainda vale.
    func wasSent(_ id: UUID, now: Date = .now) -> Bool { (sentUntil[id]).map { now < $0 } ?? false }

    private func noteSent(_ id: UUID, entry: Entry, now: Date) {
        let validTo = Date(timeIntervalSince1970: TimeInterval(OneInchProtocol.expiration(ofTraits: entry.oneInch.order.makerTraits)))
        sentUntil = sentUntil.filter { now < $0.value }
        sentUntil[id] = max(validTo, now).addingTimeInterval(86_400)
    }

    /// H2 (17/12/2026): estende ate `until` a vida das entradas ainda vivas destes planos (o envio do lote, que pode passar dos
    /// 10 minutos da montagem). Nunca ressuscita uma entrada ja vencida.
    func keep(_ ids: [UUID], until: Date, now: Date = .now) {
        for id in ids {
            guard var entry = plans[id], entry.alive(now) else { continue }
            entry.keptUntil = max(entry.keptUntil ?? until, until)
            plans[id] = entry
        }
    }

    /// H2: o plano saiu daqui por uma resposta certa (`finish`) nas ultimas 24 h.
    func wasFinished(_ id: UUID) -> Bool { finishedAt[id] != nil }

    func store(id: UUID, cow: CoWLimitOrderPlan?, oneInch: OneInchLimitOrderPlan, existingCoWUID: [UInt8]? = nil, now: Date = .now) {
        plans = plans.filter { $0.value.alive(now) }
        plans[id] = Entry(cow: cow, oneInch: oneInch, existingCoWUID: cow == nil ? existingCoWUID : nil, storedAt: now)
    }

    func entry(_ id: UUID, now: Date = .now) -> Entry? {
        guard let entry = plans[id], entry.alive(now) else { return nil }
        return entry
    }

    /// Auditoria 4 de 17/12/2026, L-3: `restoring`, a entrada que o envio leu no comeco. A entrada que venceu (10 min sem
    /// envio) e foi podada por outro plano entre a leitura e a marca volta com ela: a marca de envio nunca se perde.
    func update(_ id: UUID, now: Date = .now, restoring: Entry? = nil, _ change: (inout Entry) -> Void) {
        if plans[id] == nil, let restoring { plans[id] = restoring }
        if var entry = plans[id] {
            change(&entry)
            plans[id] = entry
            // M-A: a marca de envio e escrita no mesmo passo que liga `prerequisitesSent`, `cowSent` ou `oneInchSent`.
            if entry.prerequisitesSent || entry.cowSent || entry.oneInchSent { noteSent(id, entry: entry, now: now) }
        }
    }

    /// M-A: a 1inch nao chegou a sair do aparelho (`notSent`) e nada mais saiu deste plano: a marca de envio sai.
    func forgetSentIfNothingSent(_ id: UUID) {
        guard let entry = plans[id], !entry.prerequisitesSent, !entry.cowSent, !entry.oneInchSent else { return }
        sentUntil[id] = nil
    }

    func finish(_ id: UUID, now: Date = .now) {
        plans[id] = nil
        finishedAt = finishedAt.filter { now.timeIntervalSince($0.value) < 86_400 }
        finishedAt[id] = now
    }

    /// As bases dos cancelamentos da 1inch montados (`planOneInchCancel`), pelo id do plano: o envio as devolve com a
    /// transacao (`TradeSubmission.oneInchCancels`), e o app grava as duas juntas.
    private var cancelBases: [UUID: (base: OneInchCancelBase?, hashes: [[UInt8]], storedAt: Date)] = [:]

    /// O cancelamento na rede de uma ordem da CoW montado (`planCancel`), pelo id do plano: o UID e a base (nil se a rede
    /// nao respondeu). O envio os devolve com a transacao (`TradeSubmission.cowCancels`).
    private var cowCancels: [UUID: (uid: [UInt8], base: CoWCancelBase?, storedAt: Date)] = [:]

    func storeCoWCancel(id: UUID, uid: [UInt8], base: CoWCancelBase?, now: Date = .now) {
        cowCancels = cowCancels.filter { now.timeIntervalSince($0.value.storedAt) < 86_400 }
        cowCancels[id] = (uid, base, now)
    }

    func cowCancel(_ id: UUID) -> (uid: [UInt8], base: CoWCancelBase?)? {
        cowCancels[id].map { ($0.uid, $0.base) }
    }

    func storeCancel(id: UUID, base: OneInchCancelBase?, hashes: [[UInt8]], now: Date = .now) {
        cancelBases = cancelBases.filter { now.timeIntervalSince($0.value.storedAt) < 86_400 }
        cancelBases[id] = (base, hashes, now)
    }

    func cancel(_ id: UUID) -> (base: OneInchCancelBase?, hashes: [[UInt8]])? {
        cancelBases[id].map { ($0.base, $0.hashes) }
    }

    /// A ordem da 1inch assinada aqui com este hash e este dono, que ja saiu (ou pode ter saido) sem resposta certa: o
    /// cancelamento na cadeia a monta daqui quando a 1inch nao a lista.
    func sentOrder(hash: [UInt8], maker: EVMAddress, now: Date = .now) -> OneInchLimitOrderPlan? {
        plans.values.first { $0.oneInchSent && $0.alive(now) && $0.oneInch.orderHash == hash && $0.oneInch.order.maker == maker }?.oneInch
    }
}

/// A lista da 1inch de cada dono por rede (`statuses` 1,2,3, a das ordens abertas), guardada por 5 minutos: a lista de
/// ordens rele a cada 6 segundos, e a 1inch nao recebe o endereco a cada leitura. A chave e uma so para todos os usuarios, e
/// o plano gratis da 1inch da 60 pedidos por minuto e 100 mil por mes para a conta inteira; acima disso ela responde 429
/// (pentest de 29/11/2026). O que a rede diz de cada ordem guardada (a faixa do invalidador, o filledAmount da CoW, o saldo)
/// continua lido a cada leitura: uma execucao ou um cancelamento aparece na leitura seguinte, sem perguntar a 1inch. A 1inch
/// fora do ar ou com o 429: vale a ultima lista guardada, mesmo vencida, e a 1inch nao e chamada de novo para esse dono nessa
/// rede por 60 s, o dobro a cada falha seguida, ate 5 minutos (sem lista guardada, a mesma falha volta sem chamar). Duas
/// leituras ao mesmo tempo da mesma chave fazem uma chamada so. A descoberta da fria (`hasOneInchOrders`) passa por aqui
/// tambem. Sai (a lista e a espera) quando este motor envia ou cancela uma ordem da 1inch desse dono nessa rede. O plano
/// pergunta de novo, sem o cache.
actor OneInchOrdersCache {
    static let lifetime: TimeInterval = 5 * 60
    static let firstBackoff: TimeInterval = 60
    static let maximumBackoff: TimeInterval = 5 * 60

    private struct Failure {
        let error: any Error
        let until: Date
        let streak: Int
    }

    private let clock: @Sendable () -> Date
    private var entries: [String: (list: OneInchOrderList, at: Date)] = [:]
    /// A ultima falha de cada chave: ate `until`, nenhuma chamada a 1inch.
    private var failures: [String: Failure] = [:]
    /// A chamada em voo de cada chave: quem chega no meio espera a mesma resposta.
    private var inFlight: [String: (token: UUID, generation: Int, task: Task<OneInchOrderList, any Error>)] = [:]
    /// Muda a cada `invalidate`: uma leitura que comecou antes nao grava a lista velha por cima.
    private var generations: [String: Int] = [:]

    init(clock: @escaping @Sendable () -> Date = { Date() }) {
        self.clock = clock
    }

    static func key(_ owner: EVMAddress, _ chain: Chain) -> String { "\(chain.id)|\(Hex.encode(owner.bytes))" }

    /// A espera depois de `streak` falhas seguidas: 60 s, 120 s, 240 s, e dali em diante 5 minutos.
    static func backoff(streak: Int) -> TimeInterval {
        var wait = firstBackoff
        for _ in 1..<max(streak, 1) where wait < maximumBackoff { wait *= 2 }
        return min(wait, maximumBackoff)
    }

    func list(owner: EVMAddress, chain: Chain, read: @escaping @Sendable () async throws -> OneInchOrderList) async throws -> OneInchOrderList {
        let key = Self.key(owner, chain)
        let now = clock()
        if let entry = entries[key], now.timeIntervalSince(entry.at) < Self.lifetime { return entry.list }
        if let failure = failures[key], now < failure.until {
            // Na espera depois de uma falha: a ultima lista, mesmo vencida, ou a mesma falha, sem chamar a 1inch.
            if let stale = entries[key] { return stale.list }
            throw failure.error
        }
        let generation = generations[key, default: 0]
        if let running = inFlight[key], running.generation == generation { return try await running.task.value }
        let token = UUID()
        let task = Task { try await self.fetch(key: key, token: token, generation: generation, read: read) }
        inFlight[key] = (token, generation, task)
        return try await task.value
    }

    /// A chamada de fato, uma por chave de cada vez: grava a lista ou a falha (so se nada invalidou no meio).
    private func fetch(key: String, token: UUID, generation: Int,
                       read: @Sendable () async throws -> OneInchOrderList) async throws -> OneInchOrderList {
        defer { if inFlight[key]?.token == token { inFlight[key] = nil } }
        let list: OneInchOrderList
        do {
            list = try await read()
        } catch {
            guard generations[key, default: 0] == generation else { throw error }
            // Sem resposta, ou o limite da conta (429): a espera cresce, e vale a ultima lista guardada.
            let streak = (failures[key]?.streak ?? 0) + 1
            if failures.count > 64 { failures.removeAll() }
            failures[key] = Failure(error: error, until: clock().addingTimeInterval(Self.backoff(streak: streak)), streak: streak)
            if let stale = entries[key] { return stale.list }
            throw error
        }
        guard generations[key, default: 0] == generation else { return list }
        failures[key] = nil
        if entries.count > 64 { entries.removeAll() }
        entries[key] = (list, clock())
        return list
    }

    /// A ultima leitura desta chave falhou (a lista devolvida, se houve, e a velha): a lista diz que a 1inch nao respondeu.
    func failing(owner: EVMAddress, chain: Chain) -> Bool {
        failures[Self.key(owner, chain)] != nil
    }

    func invalidate(owner: EVMAddress, chain: Chain) {
        let key = Self.key(owner, chain)
        entries[key] = nil
        failures[key] = nil
        inFlight[key] = nil
        generations[key, default: 0] += 1
    }
}

/// Precos em dolar, como texto decimal, por id do CoinGecko. Servem para comparar
/// provedores (gas convertido para o token comprado) e para a checagem de sanidade contra
/// o oraculo. Nunca entram no minimo garantido, que e decodificado da calldata. O mesmo
/// oraculo das outras redes (Support/MarketReference.swift).
typealias EVMPriceOracle = TradePriceOracle
typealias EVMMarketPriceOracle = MarketPriceOracle

/// Quanto esperar pela confirmacao da autorizacao antes de enviar a ordem limite a CoW
/// (a CoW recusa ordem sem allowance).
struct EVMConfirmationPolicy: Sendable {
    let interval: Duration
    let attempts: Int
    /// O prazo da espera inteira pelo relogio (14/12/2026). Antes so as tentativas limitavam: cada uma leva a pausa MAIS a
    /// leitura do recibo (tres operadores, o 429 dos RPCs publicos), e as 200 de "cerca de cinco minutos" viravam 13 minutos
    /// num envio nas duas. Passado o prazo, o mesmo fim de quando as tentativas acabam (`prerequisiteTimedOut`).
    var deadline: Duration = .seconds(300)
    /// O relogio e a pausa da espera: no app, os de verdade; os testes dao os deles, sem esperar.
    var clock: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    /// Ate cinco minutos (o prazo, ou as tentativas, o que vier primeiro), perguntando a cada 1,5 segundo: nas redes de
    /// bloco rapido a autorizacao confirma em poucos segundos, e a ordem nao deve esperar mais.
    static let standard = EVMConfirmationPolicy(interval: .milliseconds(1_500), attempts: 200)
}

/// As ordens limite planejadas e ainda nao enviadas, pelo id do `SigningPlan`.
///
/// O contrato do motor devolve so o `SigningPlan`, e o envio a CoW precisa da ordem, do
/// UID e do appData que o planejador calculou junto. Guarda so dado publico, na memoria,
/// e cada entrada sai quando a CoW responde com certeza, ou vence: em 10 minutos se a ordem
/// ainda nao foi a CoW, no validTo dela se ja foi (terceira passada da auditoria de 03/11/2026).
actor EVMPendingLimitOrders {
    static let shared = EVMPendingLimitOrders()
    static let lifetime: TimeInterval = 10 * 60

    struct Entry {
        let plan: CoWLimitOrderPlan
        /// A ordem da CoW e a gemea criada depois de uma ordem que ja esta so na 1inch (`LimitOrderRequest.twinOf`): o registro
        /// dela. Com a CoW aceitando, o envio devolve o registro das gemeas (`TradeSubmission.twin`).
        var twinOfOneInch: OneInchOrderRecord? = nil
        let storedAt: Date
        /// A autorizacao e o embrulho ja foram transmitidos uma vez: o reenvio confere o recibo antes.
        var prerequisitesSent = false
        /// A autorizacao e o embrulho ja confirmaram: o reenvio nao os manda de novo.
        var prerequisitesDone = false
        /// O appData ja esta registrado: o reenvio nao o registra de novo.
        var appDataDone = false
        /// A ordem assinada ja saiu para a CoW (ou pode ter saido): toda saida dali em diante leva a ordem,
        /// para o dono cancelar na cadeia.
        var orderSent = false
        /// Auditoria de 17/12/2026, H2: o envio do lote estende a vida do plano ate o fim do envio dele (`keep`). So dado publico.
        var keptUntil: Date? = nil

        func alive(_ now: Date) -> Bool {
            // H2: a autorizacao ja transmitida tambem segura a entrada ate o validTo (a ordem pode sair depois dela); antes, so a
            // ordem enviada, e a entrada vencia com a autorizacao no ar.
            if orderSent || prerequisitesSent, let validTo = CoWProtocol.validTo(ofUID: plan.uid) {
                return now.timeIntervalSince1970 < TimeInterval(validTo)
            }
            if let keptUntil, now < keptUntil { return true }
            return now.timeIntervalSince(storedAt) < EVMPendingLimitOrders.lifetime
        }
    }

    private var plans: [UUID: Entry] = [:]
    /// H2: os planos que sairam com resposta certa (`finish`), por 24 h: a entrada que falta e nao esta aqui nunca mandou nada.
    private var finishedAt: [UUID: Date] = [:]
    /// Auditoria 3 de 17/12/2026, M-A: os planos que mandaram alguma coisa (a autorizacao, a ordem), ate 24 h depois do validTo
    /// (`sentUntil`). So o id e a hora, na memoria.
    private var sentUntil: [UUID: Date] = [:]

    /// M-A: o plano mandou alguma coisa e a marca ainda vale.
    func wasSent(_ id: UUID, now: Date = .now) -> Bool { (sentUntil[id]).map { now < $0 } ?? false }

    private func noteSent(_ id: UUID, now: Date) {
        guard let entry = plans[id] else { return }
        let validTo = CoWProtocol.validTo(ofUID: entry.plan.uid).map { Date(timeIntervalSince1970: TimeInterval($0)) } ?? now
        sentUntil = sentUntil.filter { now < $0.value }
        sentUntil[id] = max(validTo, now).addingTimeInterval(86_400)
    }

    /// H2 (17/12/2026): estende ate `until` a vida das entradas ainda vivas destes planos. Nunca ressuscita uma vencida.
    func keep(_ ids: [UUID], until: Date, now: Date = .now) {
        for id in ids {
            guard var entry = plans[id], entry.alive(now) else { continue }
            entry.keptUntil = max(entry.keptUntil ?? until, until)
            plans[id] = entry
        }
    }

    /// H2: o plano saiu daqui por uma resposta certa (`finish`) nas ultimas 24 h.
    func wasFinished(_ id: UUID) -> Bool { finishedAt[id] != nil }

    func store(_ plan: CoWLimitOrderPlan, twinOfOneInch: OneInchOrderRecord? = nil, now: Date = .now) {
        plans = plans.filter { $0.value.alive(now) }
        plans[plan.signingPlan.id] = Entry(plan: plan, twinOfOneInch: twinOfOneInch, storedAt: now)
    }

    /// A ordem do plano, que fica no registro ate a CoW responder com certeza: o "Enviar de novo" de um
    /// envio incerto manda a mesma ordem assinada outra vez, e a CoW reconhece o UID (segunda passada da
    /// auditoria de 03/11/2026; antes ela saia no primeiro envio, e o reenvio dizia que a ordem venceu).
    /// `prerequisitesDone`: a autorizacao e o embrulho ja confirmaram, e o reenvio nao os manda de novo.
    func entry(_ id: UUID, now: Date = .now) -> Entry? {
        guard let entry = plans[id], entry.alive(now) else { return nil }
        return entry
    }

    func markPrerequisitesDone(_ id: UUID) {
        plans[id]?.prerequisitesDone = true
    }

    /// Auditoria 4 de 17/12/2026, L-3: `restoring`, a entrada que o envio leu no comeco; a podada no meio volta com ela, e a
    /// marca de envio e escrita sempre.
    func markPrerequisitesSent(_ id: UUID, restoring: Entry? = nil, now: Date = .now) {
        if plans[id] == nil, let restoring { plans[id] = restoring }
        plans[id]?.prerequisitesSent = true
        noteSent(id, now: now)
    }

    func markAppDataDone(_ id: UUID) {
        plans[id]?.appDataDone = true
    }

    func markOrderSent(_ id: UUID, restoring: Entry? = nil, now: Date = .now) {
        if plans[id] == nil, let restoring { plans[id] = restoring }
        plans[id]?.orderSent = true
        noteSent(id, now: now)
    }

    /// A CoW respondeu com certeza (criou ou recusou): a ordem sai do registro.
    func finish(_ id: UUID, now: Date = .now) {
        plans[id] = nil
        finishedAt = finishedAt.filter { now.timeIntervalSince($0.value) < 86_400 }
        finishedAt[id] = now
    }
}

/// Tudo o que o motor de troca usa da rede, junto. `live` e compartilhado pelo app
/// inteiro: o agregador guarda o circuit breaker e o cache de 10 s, e os leitores guardam
/// o `eth_chainId` ja conferido de cada provedor.
struct EVMTradeServices: Sendable {
    let aggregator: TradeAggregator
    let chainState: any EVMTradeChainReading
    let reader: EVMReader
    let cow: any EVMCoWService
    let prices: any EVMPriceOracle
    let pendingOrders: EVMPendingLimitOrders
    let confirmation: EVMConfirmationPolicy
    /// O endereco que vai aos agregadores na cotacao, a partir do dono: sorteado a cada rodada
    /// (`EVMTradeContext.quoteIntent`). Os testes com respostas gravadas usam o proprio dono.
    var quoteAddress: @Sendable (EVMAddress) -> EVMAddress = { _ in EVMTradeContext.randomAddress() }
    /// As ordens abertas do dono na CoW, guardadas para a cotacao.
    var openOrders = CoWOpenOrdersCache()
    /// A CoW da cotacao imediata da quente, pedida em segundo plano (`CoWCandidateCache`).
    var cowCandidates = CoWCandidateCache()
    var cowInQuote: CoWInQuote = .background
    /// A divisao entre provedores da cotacao imediata da quente, em segundo plano (`SplitCache`).
    var splits = SplitCache()
    /// A 1inch (ordem limite so na 1inch ou nas duas).
    var oneInch: any EVMOneInchService = OneInchClient()
    var oneInchChain: any EVMOneInchChainReading = TradeStateReader()
    var pendingOneInch: EVMPendingOneInchOrders = .shared
    /// Os cancelamentos da 1inch que a gravacao recusou (`OneInchCancelMemory`): o do processo no app.
    var cancelMemory: OneInchCancelMemory = .shared
    /// Onde cada ordem da 1inch foi vista aberta (`OneInchFillMemory`): o do processo no app.
    var fillMemory: OneInchFillMemory = .shared
    /// Os envios da 1inch em curso neste processo e as ordens ja tentadas (`OneInchOrderRecords.SendState`, 14/12/2026): o do
    /// processo no app; os testes, cada motor o seu.
    var oneInchSendState: OneInchOrderRecords.SendState = .shared
    /// A lista da 1inch guardada por 5 minutos (`OneInchOrdersCache`).
    var oneInchOrders = OneInchOrdersCache()
    /// O que os livros disseram de cada par (`LimitSupportCache`).
    var limitSupport = LimitSupportCache()
    /// A taxa medida dos tokens fora da lista (`TransferFeeCache`).
    var transferFees = TransferFeeCache()
    /// C1: a taxa que a simulacao do dono achou num token que a sonda nao mediu (`EVMTradeEngine.unmeasuredFee`).
    var simulatedFees = TransferFeeCache()
    /// O intervalo entre as duas consultas ao livro que dizem que ele nao tem a ordem guardada (`bookRefusesForGood`).
    var absentRecheck: Duration = .seconds(3)
    /// Auditoria 4 de 17/12/2026, L-1: as transacoes que este motor ja entregou a uma transmissao (`EVMBroadcastLedger`).
    var broadcastLedger = EVMBroadcastLedger()
    /// A pausa entre as tentativas de enviar a mesma ordem assinada a CoW logo depois de a autorizacao confirmar
    /// (`EVMTradeEngine.lagRetryInterval`). No app, a espera de verdade; os testes dao a deles, sem esperar.
    var pause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// A hora em que a validade da cotacao e conferida (o plano, a ordem da CoW e a divisao guardada). No app, o relogio do
    /// sistema; os testes dao o deles (o mesmo do `TradeAggregator`), para o resultado nao depender de quanto o teste
    /// esperou na fila.
    var now: @Sendable () -> Date = { Date() }
    /// A hora do plano da ordem limite (o prazo do plano e o `validTo`). No app, o relogio do sistema; os testes que comparam
    /// dois planos byte a byte dao a deles.
    var limitClock: @Sendable () -> Date = { Date() }

    static let live: EVMTradeServices = {
        let chain = TradeStateReader()
        var services = EVMTradeServices(
            aggregator: TradeAggregator(), chainState: chain, reader: .shared, cow: CoWClient(),
            prices: EVMMarketPriceOracle(service: .shared), pendingOrders: .shared, confirmation: .standard
        )
        services.oneInchChain = chain
        return services
    }()
}
