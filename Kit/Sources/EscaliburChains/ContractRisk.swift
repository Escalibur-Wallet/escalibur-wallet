import EscaliburCore

/// O que a leitura de um contrato de terceiro achou: o token que o dono tem, adiciona a
/// mao ou compra na troca, ou o contrato que e destino de um envio.
///
/// Nunca diz que o contrato e seguro. O leitor so reconhece padroes conhecidos (funcoes
/// com o nome padrao, opcodes, proxies padrao, extensoes do Token-2022); um contrato que
/// esconde o golpe na logica interna, com outro nome de funcao ou numa implementacao que
/// ainda vai ser trocada, passa sem achado. Por isso a ausencia de achado e
/// `nothingFound`, nunca "seguro".
///
/// Sem texto de interface aqui: cada achado traz os dados (endereco, assinaturas, taxa)
/// para a tela montar a frase. Os niveis saem de `ContractRisk.rules`, uma tabela so.
///
/// Regras para quem escrever a tela (iOS e Android):
///
/// - Nunca "seguro", "verificado", "auditado", "confiavel", "aprovado" ou "nao e golpe" por
///   causa desta leitura. Nada de selo verde, de check, de cor ou icone de "ok", nem de lista
///   de conferencias que passaram. Excecao (pedido do dono, 14/12/2026): o check verde de
///   "Nenhum sinal de risco encontrado" no cartao (`ContractReading.clears`), so com
///   `nothingFound`, a leitura completa e sem achado, e num destes casos: o token da lista
///   conferida (ali o teste da venda nao roda, de proposito), com "Nao testa a venda nem e
///   garantia." embaixo; ou, fora da lista, so com a venda testada que passou (`.sold`), com
///   "Nao e garantia." embaixo (pentest de 15/12/2026, D10: o texto antes dizia que o verde
///   exigia sempre a venda testada, e o codigo dava o verde ao token da lista sem ela).
/// - `verdict == .info` e `nothingFound` usam a mesma cor neutra. `nothingFound` diz o limite:
///   por exemplo, "Nada conhecido foi encontrado. Golpes que impedem a venda ou cobram taxa
///   escondida podem nao aparecer."
/// - Venda simulada (`sale == .sold`): nunca "pode vender", "sem taxa" ou "aprovado". A taxa
///   e "taxa medida no teste", 0% inclusive, e a ressalva vai na mesma faixa, com os numeros de
///   `EVMSaleTest` (valor testado, minutos entre compra e venda): "Testamos agora comprar e
///   vender um valor pequeno, N minutos depois, pela Uniswap V2. Compras maiores, vendas mais
///   tarde ou por outro caminho podem ser barradas. Isso nao garante a sua venda. O contrato
///   pode perceber a simulacao, o dono pode bloquear vendas depois da sua compra, e a troca
///   pode passar por outro caminho."
/// - Sem graus dentro da cautela: `.sold` nunca clareia a faixa, nunca sobe acima de outro
///   achado, nunca agrupa os outros sob "venda testada". Cautela com 0% medido usa a cor de
///   cautela, nao a neutra.
/// - `.sold` nunca substitui a simulacao da rota real na troca. Na revisao da troca, se o
///   valor do dono for maior que `EVMSaleTest.testedValue`, a tela diz que o teste foi com
///   um valor menor.
/// - O pior veredito visto na sessao para aquele token nao cai sem explicacao (so na memoria,
///   nunca guardado entre sessoes).
/// - `sellReverted` e `sellOnlyThroughRouter`: "a venda foi barrada no teste", nunca "golpe
///   confirmado". `buyReverted`: "a compra foi barrada no teste", sem a palavra golpe.
///   `directSaleUntested`: "venda por outro caminho nao testada", nunca "falhou".
///   `sellLimitedInTest`: "no teste, so uma venda pequena e mais tarde passou".
///   `tokenReadBroken`: "o token nao informa o saldo direito". `readsBlockData`: "o contrato
///   le dados do bloco que servem para reconhecer um teste". `simulationRecognizable`: "nesta
///   rede o contrato consegue reconhecer o teste".
/// - `saleNotSimulated` diz "venda nao testada", com o motivo, nunca "falhou". Na Solana o
///   motivo e `notTestedOnNetwork`: "nesta rede a venda nao e testada".
/// - Solana nao tem simulacao de venda: token da lista pode dar `nothingFound`, e o texto diz
///   que a venda nao foi testada; fora da lista, e cautela (`notTestedOnNetwork`).
///   Pedido do dono (14/12/2026): o cartao da tela nao mostra mais a venda nao testada (nem
///   painel, nem frase); o achado e o veredito daqui continuam iguais.
/// - Enquanto le, a faixa diz "lendo"; nunca fica sem faixa. Erro de leitura (a busca lancou,
///   inclusive por tempo) vira "Nao deu para ler este contrato agora", nunca `nothingFound`.
/// - A leitura e cancelada ao sair da tela, nao e guardada entre sessoes, e e refeita a cada
///   revisao de compra.
/// - O aviso so soma aos avisos que a troca e o envio ja mostram (token fora da lista,
///   `TokenSafety`, destino que e contrato); nunca tira nem suaviza um deles.
/// - `destinationRisk` so roda na revisao do envio, com o destino ja escolhido, nunca a
///   cada tecla digitada no campo do endereco.
public struct ContractRisk: Sendable, Equatable {
    public enum Level: Int, Sendable, Codable, Comparable, CaseIterable {
        case info = 0
        case caution = 1
        case high = 2

        public static func < (lhs: Level, rhs: Level) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// O resumo para a faixa da tela.
    public enum Verdict: Sendable, Equatable {
        case high
        case caution
        case info
        /// Nenhum padrao conhecido apareceu. Nao quer dizer seguro.
        case nothingFound
    }

    /// Onde o contrato aparece para o dono.
    public enum Subject: Sendable, Equatable {
        /// Um token: o que ele tem, adiciona a mao ou compra na troca. `listed`: esta na
        /// lista embarcada de tokens verificados (`TokenRegistry.listed`), e os poderes do
        /// emissor (USDT e USDC bloqueiam e sao proxy de verdade) viram `info`.
        case token(listed: Bool)
        /// O destino de um envio, que e contrato.
        case destination
    }

    /// Um achado, com os dados para o texto.
    public enum Finding: Sendable, Equatable {
        /// A propria fonte marcou como golpe (`TokenSafety.Reason.flaggedBySource`).
        case flaggedBySource
        /// O endereco do token nao tem codigo.
        case noCode
        /// Destino com delegacao EIP-7702: a conta e de uma pessoa, e o contrato apontado
        /// age por ela.
        case delegatedAccount(to: EVMAddress)
        /// Token num endereco com delegacao EIP-7702: e conta de pessoa, nao contrato de token.
        case delegatedToken(to: EVMAddress)
        /// Codigo num formato que o leitor nao le (EOF) ou grande demais.
        case unsupportedCode
        /// O despachante tem funcoes, mas falta alguma das basicas de um ERC-20.
        case missingTokenFunctions(missing: [String])
        /// O leitor nao achou o despachante (Vyper com tabela, codigo ofuscado): nada
        /// sobre funcoes foi conferido.
        case noRecognizedFunctions
        /// SELFDESTRUCT em algum codigo lido.
        case selfDestruct
        /// CALLCODE em algum codigo lido (opcode antigo, roda codigo alheio no proprio estado).
        case callCode
        /// DELEGATECALL na implementacao: ela roda codigo de outro endereco.
        case delegateCall
        /// Proxy: o codigo pode ser trocado. `admin`: quem troca pelo proxy, se o slot diz.
        case upgradeableProxy(kind: EVMProxyKind, implementation: EVMAddress?, admin: EVMAddress?)
        /// Clone minimo. `fixed`: a cadeia inteira foi lida, so de clones, e termina num
        /// codigo sem DELEGATECALL; so entao a tela pode dizer que o codigo e fixo.
        case minimalClone(implementation: EVMAddress, fixed: Bool)
        /// O codigo que roda nao foi lido: proxy fora do padrao (DELEGATECALL sem slot
        /// conhecido), implementacao sem codigo, laco, cadeia longa demais ou formato que
        /// o leitor nao le.
        case implementationMissing(EVMAddress?)
        /// A implementacao saiu de um slot que o codigo do proxy nao usa (ou de um slot
        /// preenchido num codigo sem DELEGATECALL): o slot pode ser isca.
        case implementationUnconfirmed(EVMAddress?)
        /// Slot de proxy com palavra que nao e endereco.
        case malformedProxySlot(slot: [UInt8])
        /// Uma familia de funcao perigosa, com as assinaturas que apareceram.
        case ownerPower(EVMOwnerPower, signatures: [String])
        /// `paused()` respondeu verdadeiro.
        case paused
        /// `owner()` (ou `getOwner()`) responde zero ou `0x...dEaD`. Contexto, nunca boa
        /// noticia: o contrato pode ter outro controle (outra variavel, papel, dono pendente).
        case ownerRenounced
        /// O dono atual, pelo `owner()` ou `getOwner()`.
        case owner(EVMAddress)
        /// `totalSupply()` respondeu zero.
        case zeroSupply
        /// Uma sonda que o codigo tem nao deu resposta (fontes sem acordo, rede, resposta
        /// fora do formato). A assinatura da funcao.
        case probeUnread(signature: String)
        // Solana
        /// Alguem ainda pode criar token.
        case mintAuthority(SolanaPublicKey)
        /// Alguem pode congelar a conta de token de qualquer um.
        case freezeAuthority(SolanaPublicKey)
        /// Alguem pode mudar a taxa de transferencia do Token-2022 (mesmo que hoje seja zero).
        case transferFeeAuthority(SolanaPublicKey)
        /// Alguem pode pausar o token (Token-2022), mesmo que hoje nao esteja pausado.
        case pauseAuthority(SolanaPublicKey)
        /// Alguem pode ligar ou trocar o programa chamado em cada transferencia (Token-2022).
        case transferHookAuthority(SolanaPublicKey)
        /// Extensao do Token-2022 que muda o que uma transferencia faz.
        case token2022(SolanaMintExtension)
        // Simulacao de compra e venda (`EVMSellSimulation`)
        /// Comprou, e a venda reverteu: o golpe "compra mas nao vende". Tambem a rodada da venda
        /// quebrada pelo token depois da compra (`EVMSellUnavailable.saleRoundBroke`).
        case sellReverted
        /// A compra reverteu.
        case buyReverted
        /// As taxas medidas na compra, na venda e a perda de ida e volta, em pontos-base. Sai
        /// sempre que a simulacao vendeu, mesmo 0/0: e "taxa medida no teste", nunca "sem taxa".
        /// O nivel sai da ida e volta.
        case transferTax(buyBps: Int, sellBps: Int?, roundTripBps: Int)
        /// O router vendeu, e a venda direta ao par ou a venda por outro contrato reverteu (ou
        /// a por outro contrato cobrou 50% ou mais): a venda so funciona por um caminho (o
        /// agregador da troca real vende por outro contrato).
        case sellOnlyThroughRouter
        /// A venda pelo router reverteu, e uma pequena (10%), mais tarde, passou: a venda tem
        /// limite no teste.
        case sellLimitedInTest
        /// A compra passou e o `balanceOf` do token nao responde direito.
        case tokenReadBroken
        /// Nesta rede o contrato consegue reconhecer o teste (bloco de menos de 1 s, ou o L1
        /// congelado no bloco simulado).
        case simulationRecognizable
        /// A venda direta no par nao foi conferida.
        case directSaleUntested
        /// O codigo le BASEFEE ou PREVRANDAO: dados do bloco que servem para reconhecer uma
        /// simulacao.
        case readsBlockData
        /// DELEGATECALL sem proxy padrao (o caso do Safe): o codigo que roda e de outro endereco.
        case delegateCallWithoutProxy
        /// Nao deu para simular a venda, e o motivo. Num token fora da lista e cautela:
        /// ler menos nunca da nota melhor.
        case saleNotSimulated(EVMSellUnavailable)
    }

    public struct Item: Sendable, Equatable {
        public let finding: Finding
        public let level: Level

        public init(finding: Finding, level: Level) {
            self.finding = finding
            self.level = level
        }
    }

    /// Os achados, do mais grave ao mais leve.
    public let items: [Item]
    /// O resultado da simulacao de compra e venda, com as taxas medidas (mesmo zero), para
    /// a tela. Nil: nao rodou (token da lista, destino, ou outra rede).
    public let sale: EVMSellOutcome?

    public var verdict: Verdict {
        switch items.map(\.level).max() {
        case .high: return .high
        case .caution: return .caution
        case .info: return .info
        case nil: return .nothingFound
        }
    }

    public var nothingFound: Bool { items.isEmpty }

    public var findings: [Finding] { items.map(\.finding) }

    // MARK: Regras

    /// A chave de cada achado na tabela de regras.
    public enum Tag: String, Sendable, CaseIterable, Hashable {
        case flaggedBySource, noCode, delegatedAccount, delegatedToken, unsupportedCode, missingTokenFunctions, noRecognizedFunctions
        case selfDestruct, callCode, delegateCall
        case proxyWithAdmin, proxyWithoutAdmin, minimalClone, implementationMissing, implementationUnconfirmed, malformedProxySlot
        case blocklist, freeze, adjustableFee, sellLimit, tradingSwitch, mint, burnOthers, upgrade, reclaimOwnership
        case paused, ownerRenounced, owner, zeroSupply, probeUnread
        case mintAuthority, freezeAuthority, transferFeeAuthority, pauseAuthority, transferHookAuthority
        case unreadDelegation, sellReverted, buyReverted, taxAboveHalf, taxAboveTenth, taxMeasured, saleNotSimulated
        case sellOnlyThroughRouter, directSaleUntested, readsBlockData, sellLimitedInTest, tokenReadBroken, simulationRecognizable
        case transferFee, permanentDelegate, transferHook, nonTransferable, defaultAccountStateFrozen, solanaPaused, unknownExtension
    }

    /// Uma linha da tabela, com um nivel por assunto: token fora da lista, token da lista
    /// embarcada (nunca `high`; o codigo garante) e destino de envio.
    public struct Rule: Sendable, Equatable {
        public let unlisted: Level
        public let listed: Level
        public let destination: Level

        init(_ unlisted: Level, listed: Level = .info, destination: Level? = nil) {
            self.unlisted = unlisted
            self.listed = listed
            self.destination = destination ?? unlisted
        }
    }

    /// A tabela do veredito. Mudar um nivel e mudar uma linha.
    public static let rules: [Tag: Rule] = [
        // Golpe dito pela fonte, codigo que se apaga, token que nao e token. Na lista, ficam
        // em cautela: indicam erro na lista ou codigo trocado.
        .flaggedBySource: Rule(.high, listed: .caution),
        .noCode: Rule(.high, listed: .caution),
        .missingTokenFunctions: Rule(.high, listed: .caution),
        .selfDestruct: Rule(.high, listed: .caution),
        .delegatedToken: Rule(.high, listed: .caution),
        // Simulacao de venda: o que o bytecode nao mostra. Na lista a simulacao nao roda; se
        // rodar, venda que reverte ou taxa alta indicam codigo trocado.
        .sellReverted: Rule(.high, listed: .caution),
        .taxAboveHalf: Rule(.high, listed: .caution),
        .taxAboveTenth: Rule(.caution),
        // Venda que passou num token fora da lista continua cautela: a simulacao nunca rebaixa.
        .taxMeasured: Rule(.caution, destination: .info),
        .sellOnlyThroughRouter: Rule(.high, listed: .caution),
        .tokenReadBroken: Rule(.high, listed: .caution),
        .sellLimitedInTest: Rule(.caution),
        .simulationRecognizable: Rule(.caution, destination: .info),
        .directSaleUntested: Rule(.caution, destination: .info),
        .readsBlockData: Rule(.caution, destination: .info),
        .buyReverted: Rule(.caution),
        .saleNotSimulated: Rule(.caution, destination: .info),
        // Poder do dono sobre o saldo de quem tem o token. O dono renunciado nao rebaixa
        // nada: `owner()` e um valor que o contrato escolhe.
        .blocklist: Rule(.caution),
        .freeze: Rule(.caution),
        .adjustableFee: Rule(.caution),
        .sellLimit: Rule(.caution),
        .tradingSwitch: Rule(.caution),
        .mint: Rule(.caution),
        // Tirar o saldo de outra conta e pior que bloquear: e o saldo que sai.
        .burnOthers: Rule(.high),
        .upgrade: Rule(.caution),
        .reclaimOwnership: Rule(.caution),
        .proxyWithAdmin: Rule(.caution),
        .implementationMissing: Rule(.caution),
        .implementationUnconfirmed: Rule(.caution),
        .malformedProxySlot: Rule(.caution),
        .callCode: Rule(.caution),
        .unsupportedCode: Rule(.caution),
        .paused: Rule(.caution),
        .probeUnread: Rule(.caution),
        // Num token, leitura que nao chega na logica e cautela; num destino, so para saber.
        .noRecognizedFunctions: Rule(.caution, destination: .info),
        .delegateCall: Rule(.caution, destination: .info),
        .proxyWithoutAdmin: Rule(.caution, destination: .info),
        // DELEGATECALL sem proxy padrao: o destino que e um Safe nao grita (o envio ja avisa
        // que o destino e contrato); o token, sim.
        .unreadDelegation: Rule(.caution, destination: .info),
        // So para saber.
        .minimalClone: Rule(.info),
        .delegatedAccount: Rule(.info),
        .ownerRenounced: Rule(.info),
        .owner: Rule(.info),
        .zeroSupply: Rule(.info),
        // Solana: as autoridades do mint e as extensoes do Token-2022.
        .mintAuthority: Rule(.caution),
        .freezeAuthority: Rule(.caution),
        .transferFeeAuthority: Rule(.caution),
        .pauseAuthority: Rule(.caution),
        .transferHookAuthority: Rule(.caution),
        .transferFee: Rule(.caution),
        .transferHook: Rule(.caution),
        .defaultAccountStateFrozen: Rule(.caution),
        .solanaPaused: Rule(.caution),
        .unknownExtension: Rule(.caution),
        .permanentDelegate: Rule(.high),
        .nonTransferable: Rule(.high),
    ]

    /// O nivel de um achado para o assunto. Token da lista nunca passa de `caution`.
    public static func level(_ tag: Tag, subject: Subject) -> Level {
        let rule = rules[tag] ?? Rule(.caution)
        switch subject {
        case .token(listed: true): return min(rule.listed, .caution)
        case .token(listed: false): return rule.unlisted
        case .destination: return rule.destination
        }
    }

    /// Os itens prontos (para os testes montarem um recorte).
    init(items: [Item], sale: EVMSellOutcome?) {
        self.items = items
        self.sale = sale
    }

    /// Os achados com os niveis da tabela, em ordem (para os testes e a previa de depuracao das telas).
    public init(findings: [Finding], subject: Subject, sale: EVMSellOutcome? = nil) {
        self.sale = sale
        var seen: [Finding] = []
        for finding in findings where !seen.contains(finding) { seen.append(finding) }
        let items = seen.map { Item(finding: $0, level: Self.level($0.tag, subject: subject)) }
        // Do mais grave ao mais leve; no mesmo nivel, a ordem em que foram achados.
        self.items = items.enumerated().sorted { a, b in
            a.element.level != b.element.level ? a.element.level > b.element.level : a.offset < b.offset
        }.map(\.element)
    }

    // MARK: EVM (e Tron, com o mesmo codigo)

    /// O veredito de um contrato EVM, puro sobre o que o leitor juntou.
    public static func assess(evm evidence: EVMContractEvidence, subject: Subject, flaggedBySource: Bool = false) -> ContractRisk {
        let isToken: Bool
        if case .token = subject { isToken = true } else { isToken = false }
        var out: [Finding] = []
        if isToken, flaggedBySource { out.append(.flaggedBySource) }
        if case .token(let listed) = subject { out += saleFindings(evidence.sale, listed: listed) }
        let sale = isToken ? evidence.sale : nil

        switch evidence.code.format {
        case .empty:
            // Destino sem codigo e uma conta comum: nada a ler.
            if isToken { out.append(.noCode) }
            return ContractRisk(findings: out, subject: subject, sale: sale)
        case .delegation(let target):
            out.append(isToken ? .delegatedToken(to: target) : .delegatedAccount(to: target))
            if let delegate = evidence.delegationCode {
                if delegate.hasSelfDestruct { out.append(.selfDestruct) }
                if delegate.hasCallCode { out.append(.callCode) }
            }
            return ContractRisk(findings: out, subject: subject, sale: sale)
        case .unsupported:
            out.append(.unsupportedCode)
            return ContractRisk(findings: out, subject: subject, sale: sale)
        case .legacy, .minimalClone:
            break
        }

        // Opcodes de qualquer codigo lido contam.
        let scans = evidence.scans
        if scans.contains(where: \.hasSelfDestruct) { out.append(.selfDestruct) }
        if scans.contains(where: \.hasCallCode) { out.append(.callCode) }
        if isToken, scans.contains(where: \.readsBlockEnvironment) { out.append(.readsBlockData) }
        if scans.contains(where: { $0.format == .unsupported }) { out.append(.unsupportedCode) }
        for index in evidence.malformedSlots where EVMProxySlots.all.indices.contains(index) {
            out.append(.malformedProxySlot(slot: EVMProxySlots.all[index]))
        }
        if let idle = evidence.idleProxySlot { out.append(.implementationUnconfirmed(idle)) }

        // A cadeia de proxy.
        let logic = evidence.logic
        let onlyClones = evidence.proxies.allSatisfy { $0.kind == .minimalClone }
        let fixed = onlyClones && logic?.format == .legacy && logic?.hasDelegateCall == false
        for proxy in evidence.proxies {
            if proxy.kind == .minimalClone, let implementation = proxy.implementation {
                out.append(.minimalClone(implementation: implementation, fixed: fixed))
            } else {
                out.append(.upgradeableProxy(kind: proxy.kind, implementation: proxy.implementation, admin: proxy.admin))
                if !proxy.confirmed { out.append(.implementationUnconfirmed(proxy.implementation)) }
            }
        }
        if evidence.proxies.isEmpty, case .minimalClone(let implementation) = evidence.code.format {
            // Clone sem a implementacao lida.
            out.append(.minimalClone(implementation: implementation, fixed: false))
            out.append(.implementationMissing(implementation))
        } else if evidence.proxies.isEmpty, evidence.code.hasDelegateCall {
            // DELEGATECALL sem proxy padrao: o codigo que roda e de outro endereco, nao lido.
            out.append(.delegateCallWithoutProxy)
        } else if !evidence.proxies.isEmpty, logic == nil {
            out.append(.implementationMissing(Self.missingAddress(evidence)))
        } else if !evidence.proxies.isEmpty, logic?.hasDelegateCall == true {
            out.append(.delegateCall)
        }

        // Funcoes: so com o codigo que roda de verdade lido (o da implementacao, no proxy).
        if let logic, logic.format == .legacy {
            if logic.selectors.count < minimumSelectors {
                out.append(.noRecognizedFunctions)
            } else if isToken, !(evidence.proxies.isEmpty && logic.hasDelegateCall) {
                // Com DELEGATECALL sem proxy, as basicas podem estar no codigo nao lido: a
                // falta dele ja e achado, e "nao e token" seria falso alto.
                let missing = EVMKnownFunctions.tokenBasics.filter { !logic.has($0.selector) }
                if !missing.isEmpty { out.append(.missingTokenFunctions(missing: missing.map(\.signature))) }
            }
        }
        let constants = evidence.constants
        for power in EVMOwnerPower.allCases {
            let matched = (EVMKnownFunctions.powers[power] ?? []).filter { constants.contains($0.selector) }
            if !matched.isEmpty { out.append(.ownerPower(power, signatures: matched.map(\.signature))) }
        }

        if evidence.paused == true { out.append(.paused) }
        switch evidence.owner {
        case .renounced: out.append(.ownerRenounced)
        case .active(let owner): out.append(.owner(owner))
        case .notExposed, .unread: break
        }
        if isToken, evidence.totalSupply?.isZero == true { out.append(.zeroSupply) }
        for signature in evidence.unreadProbes { out.append(.probeUnread(signature: signature)) }
        return ContractRisk(findings: out, subject: subject, sale: sale)
    }

    /// Os achados da simulacao de venda. Token fora da lista sem simulacao: `notRun`.
    static func saleFindings(_ sale: EVMSellOutcome?, listed: Bool) -> [Finding] {
        switch sale {
        case nil: return listed ? [] : [.saleNotSimulated(.notRun)]
        case .sold(let test):
            var out: [Finding] = [.transferTax(buyBps: test.buyTaxBps, sellBps: test.sellTaxBps, roundTripBps: test.roundTripBps)]
            let forwarderTaxed = (test.forwarderSellTaxBps ?? 0) >= highTaxBps
            if test.direct == .reverted || test.forwarder == .reverted || forwarderTaxed { out.append(.sellOnlyThroughRouter) }
            if test.direct == .notChecked || test.forwarder == .notChecked { out.append(.directSaleUntested) }
            if test.recognizable { out.append(.simulationRecognizable) }
            return out
        case .tokenReadBroken: return [.tokenReadBroken]
        case .sellLimitedInTest(let test):
            // O limite e a taxa medida na venda pequena: ida e volta de 50% ou mais continua alto.
            var out: [Finding] = [.sellLimitedInTest, .transferTax(buyBps: test.buyTaxBps, sellBps: test.sellTaxBps, roundTripBps: test.roundTripBps)]
            if test.recognizable { out.append(.simulationRecognizable) }
            return out
        case .buyReverted: return [.buyReverted]
        case .sellReverted: return [.sellReverted]
        // A compra passou e o token quebrou a rodada da venda: o mesmo achado e o mesmo peso da
        // venda que reverte (alto fora da lista, cautela na lista), com o texto dela.
        case .unavailable(.saleRoundBroke): return [.sellReverted]
        case .unavailable(let reason): return [.saleNotSimulated(reason)]
        }
    }

    /// Perda de ida e volta a partir disto (pontos-base): `high`; acima de `cautionTaxBps`: `caution`.
    public static let highTaxBps = 5_000
    public static let cautionTaxBps = 1_000

    static func missingAddress(_ evidence: EVMContractEvidence) -> EVMAddress? {
        switch evidence.chainProblem {
        case .noCode(let address), .notLegacy(let address), .loop(let address): return address
        case .unknownImplementation, .tooDeep, nil: return evidence.proxies.last?.implementation
        }
    }

    /// Menos funcoes que isto no despachante: o leitor nao achou o despachante de verdade,
    /// e "faltam as basicas" seria falso positivo. Um ERC-20 tem pelo menos nove.
    static let minimumSelectors = 4

    // MARK: Solana

    /// O veredito de um mint da Solana (Token ou Token-2022), puro sobre o que o mint diz.
    public static func assess(solanaMint mint: SolanaMintControl, listed: Bool, flaggedBySource: Bool = false) -> ContractRisk {
        var out: [Finding] = []
        if flaggedBySource { out.append(.flaggedBySource) }
        if let authority = mint.mintAuthority { out.append(.mintAuthority(authority)) }
        if let authority = mint.freezeAuthority { out.append(.freezeAuthority(authority)) }
        if let authority = mint.transferFeeAuthority { out.append(.transferFeeAuthority(authority)) }
        if let authority = mint.pauseAuthority { out.append(.pauseAuthority(authority)) }
        if let authority = mint.transferHookAuthority { out.append(.transferHookAuthority(authority)) }
        for ext in mint.extensions { out.append(.token2022(ext)) }
        // Fora da lista, a venda nao e testada nesta rede: nunca abaixo de cautela (decisao do
        // coordenador, a confirmar com o dono).
        if !listed { out.append(.saleNotSimulated(.notTestedOnNetwork)) }
        return ContractRisk(findings: out, subject: .token(listed: listed))
    }
}

extension ContractRisk.Finding {
    public var tag: ContractRisk.Tag {
        switch self {
        case .flaggedBySource: return .flaggedBySource
        case .noCode: return .noCode
        case .delegatedAccount: return .delegatedAccount
        case .delegatedToken: return .delegatedToken
        case .unsupportedCode: return .unsupportedCode
        case .missingTokenFunctions: return .missingTokenFunctions
        case .noRecognizedFunctions: return .noRecognizedFunctions
        case .selfDestruct: return .selfDestruct
        case .callCode: return .callCode
        case .delegateCall: return .delegateCall
        case .upgradeableProxy(let kind, _, let admin):
            // O beacon sempre tem quem troca: o dono do beacon troca a implementacao de todos.
            return admin != nil || kind == .eip1967Beacon ? .proxyWithAdmin : .proxyWithoutAdmin
        case .minimalClone: return .minimalClone
        case .implementationMissing: return .implementationMissing
        case .delegateCallWithoutProxy: return .unreadDelegation
        case .sellOnlyThroughRouter: return .sellOnlyThroughRouter
        case .sellLimitedInTest: return .sellLimitedInTest
        case .tokenReadBroken: return .tokenReadBroken
        case .simulationRecognizable: return .simulationRecognizable
        case .directSaleUntested: return .directSaleUntested
        case .readsBlockData: return .readsBlockData
        case .implementationUnconfirmed: return .implementationUnconfirmed
        case .malformedProxySlot: return .malformedProxySlot
        case .ownerPower(let power, _):
            switch power {
            case .blocklist: return .blocklist
            case .freeze: return .freeze
            case .adjustableFee: return .adjustableFee
            case .sellLimit: return .sellLimit
            case .tradingSwitch: return .tradingSwitch
            case .mint: return .mint
            case .burnOthers: return .burnOthers
            case .upgrade: return .upgrade
            case .reclaimOwnership: return .reclaimOwnership
            }
        case .paused: return .paused
        case .ownerRenounced: return .ownerRenounced
        case .owner: return .owner
        case .zeroSupply: return .zeroSupply
        case .probeUnread: return .probeUnread
        case .mintAuthority: return .mintAuthority
        case .freezeAuthority: return .freezeAuthority
        case .transferFeeAuthority: return .transferFeeAuthority
        case .pauseAuthority: return .pauseAuthority
        case .transferHookAuthority: return .transferHookAuthority
        case .sellReverted: return .sellReverted
        case .buyReverted: return .buyReverted
        case .saleNotSimulated: return .saleNotSimulated
        case .transferTax(_, _, let roundTrip):
            if roundTrip >= ContractRisk.highTaxBps { return .taxAboveHalf }
            if roundTrip > ContractRisk.cautionTaxBps { return .taxAboveTenth }
            return .taxMeasured
        case .token2022(let ext):
            switch ext {
            case .transferFee: return .transferFee
            case .permanentDelegate: return .permanentDelegate
            case .transferHook: return .transferHook
            case .nonTransferable: return .nonTransferable
            case .defaultAccountStateFrozen: return .defaultAccountStateFrozen
            case .paused: return .solanaPaused
            case .unknown: return .unknownExtension
            }
        }
    }
}
