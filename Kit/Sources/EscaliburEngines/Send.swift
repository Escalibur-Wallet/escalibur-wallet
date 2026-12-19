import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// O que o app precisa de cada rede para enviar: saber do destino, calcular o
/// maximo, montar o plano validado, transmitir e acompanhar.
///
/// Cada rede tem um motor que junta o leitor de estado (EscaliburNetwork) e o
/// planejador (EscaliburChains). O app nunca monta transacao: ele entrega a
/// intencao, e o planejador valida e monta. Nada aqui assina.
public protocol SendEngine: Sendable {
    /// O que a rede sabe do destino antes do valor: se existe, se exige tag ou memo,
    /// se e contrato.
    func destination(_ address: String, chain: Chain) async throws -> DestinationInfo

    /// Quanto do ativo pode sair agora, ja descontando reserva e taxa.
    func spendable(_ request: SendRequest) async throws -> Spendable

    /// Le o estado, valida e monta o plano. Nada e assinado aqui. O plano sai com
    /// `review.recipient` e `review.recipientTag`, que o app confere contra o digitado.
    func plan(_ request: SendRequest) async throws -> SigningPlan

    /// Transmite os mesmos bytes assinados. Devolve o id que o explorador entende,
    /// calculado localmente a partir dos bytes, nunca o que o provedor devolveu.
    func broadcast(_ signed: [SignedTransaction], chain: Chain) async throws -> String

    func status(_ id: String, chain: Chain) async -> TransferStatus

    /// O que a rede diz da transacao desta conta com este nonce (`EVMReader.Sighting`): vista por dois
    /// operadores, desconhecida de dois, ou parcial. nil sem resposta, ou onde a rede nao tem fila de nonces.
    func sighting(_ id: String, chain: Chain, from: String, nonce: UInt64) async -> EVMReader.Sighting?

    /// Quantas transacoes desta conta ja entraram num bloco (`EVMReader.minedNonce`), igual em dois operadores de leitura.
    /// nil sem resposta, ou onde a rede nao tem fila de nonces. `above`: o menor nonce da fila deste aparelho; a prova de
    /// inclusao (o piso do bloco dos planos seguintes) so e gravada quando o nonce minerado passou dele.
    func minedNonce(chain: Chain, from: String, above: UInt64?) async -> UInt64?

    /// A prova de inclusao desta conta ainda vale (`EVMReader.inclusionFloor`, dois minutos em memoria)? A marca
    /// `included` gravada na fila so segue valendo sem nova leitura do nonce minerado enquanto isto for verdade.
    func inclusionProven(chain: Chain, from: String) async -> Bool

    /// O que a rede diz de um envio sem resposta deste aparelho (`UnsureSends`). Mais fino que o `status`, onde "pendente"
    /// junta tres coisas que aqui decidem: ninguem respondeu, a rede respondeu que nao conhece, e a rede conhece mas ainda
    /// nao e final. Vai o registro inteiro: a conta que enviou (a NEAR so pergunta com ela) e o que o motor guardou
    /// (`unsureContext`). "A rede nao conhece" nunca sai de uma fonte so.
    func lookup(_ send: UnsureSend, chain: Chain) async -> SendLookup

    /// O que o motor precisa ter gravado junto do registro para perguntar pela transacao depois de o app reabrir, quando o
    /// que ele guarda na memoria nao existe mais. nil onde o id basta.
    func unsureContext(for plan: SigningPlan) -> String?

    /// O mesmo, sabendo quem assinou (`SigningWindow`). O padrao e o `unsureContext(for:)`: o envio assinado neste aparelho
    /// grava exatamente o que gravava antes. Na Escalibur Cold, a Tron grava tambem a expiracao da propria transacao, para o
    /// registro soltar com prova depois de o app reabrir (revisao da passphrase, rodada 2, B-B2).
    func unsureContext(for plan: SigningPlan, window: SigningWindow) -> String?

    /// A transacao assinada ainda pode entrar na rede? Pela hora da propria rede, nunca pelo relogio do aparelho: o ledger
    /// validado do XRP contra o LastLedgerSequence, o bloco solidificado da Tron contra a expiracao, o fechamento do ultimo
    /// ledger da Stellar contra o maxTime. Pergunta-se antes de anotar o envio sem resposta e de transmitir: `.expired` quer
    /// dizer que nada saiu e nada vai sair, e o dono monta de novo. Sem leitura, ou rede sem prazo na transacao, `.unknown`:
    /// o envio segue como sempre (anota, transmite, e fica "sem resposta" se a resposta nao vier). Hoje so a Escalibur Cold
    /// pergunta (a revisao no aparelho nao tem prazo, revisao da passphrase, rodada 2, B-B1).
    func expiry(of signed: [SignedTransaction], plan: SigningPlan, chain: Chain) async -> SignedExpiry

    /// O prazo da transacao assinada, para gravar junto do registro sem resposta antes de os bytes sairem (`UnsureSend.bound`,
    /// c-214): a ultima altura do blockhash na Solana, o `LastLedgerSequence` no XRP Ledger, o `maxTime` na Stellar. Com ele, o
    /// `lookup` prova pela rede que a transacao nao entra mais, e o registro sai em um a quatro minutos, e nao em 30. nil onde a
    /// rede nao tem essa prova aqui (o registro segue a regra de antes).
    func unsureBound(for plan: SigningPlan, signed: [SignedTransaction], window: SigningWindow) async -> UnsureBound?
}

/// Se a transacao assinada ainda vale na rede (`SendEngine.expiry`).
public enum SignedExpiry: Sendable, Equatable {
    /// A hora da rede ainda nao chegou ao prazo gravado na transacao.
    case valid
    /// A hora da rede ja passou do prazo gravado na transacao: a rede nao a aceita mais, e ela nunca foi transmitida.
    case expired
    /// Sem leitura da rede, ou rede sem prazo dentro da transacao: nada se conclui.
    case unknown
}

public struct SendRequest: Sendable {
    public let walletID: UUID
    public let chain: Chain
    public let asset: Asset
    public let account: DerivedAccount
    public let destination: String
    /// Tag de destino (XRP Ledger), memo (Stellar, Tron) ou comentario (TON).
    public let tag: String?
    public let amount: BigUInt
    public let sendAll: Bool
    public let feeLevel: FeeLevel
    public let utxoUsage: UTXOUsage?
    /// Enderecos para onde esta carteira ja enviou nesta rede, para os avisos do plano.
    public let knownAddresses: [String]
    /// EVM: o que o dono conhece nas outras redes de mesmo endereco (para onde ja enviou e os contatos de todas as redes
    /// EVM). Entra so na comparacao de endereco PARECIDO, junto de `knownAddresses`; o aviso de primeiro envio continua so
    /// com `knownAddresses`, desta rede (revisao de 01/12/2026). As outras familias ignoram.
    public let lookalikeAddresses: [String]
    /// EVM: a fila local de transacoes desta conta ainda em transito. Sem ela, as fontes
    /// de nonce tem de concordar exatamente.
    public let nonceQueue: PendingNonceQueue?
    /// Redes UTXO: as moedas de cada envio desta conta que a rede disse nao conhecer (`UnsureSends.coinsToSpend`). O envio
    /// gasta pelo menos uma de cada grupo que ainda esteja na conta, e so um dos dois pode confirmar.
    public let unsureCoins: [[String]]
    /// Quem assina e quanto tempo leva: `.coldDevice` na Escalibur Cold, e as redes que levam prazo na transacao (Tron, XRP
    /// Ledger, Stellar) o esticam para 10 minutos. As outras ignoram.
    public let signingWindow: SigningWindow

    public init(
        walletID: UUID, chain: Chain, asset: Asset, account: DerivedAccount, destination: String, tag: String?,
        amount: BigUInt, sendAll: Bool, feeLevel: FeeLevel, utxoUsage: UTXOUsage?, knownAddresses: [String] = [],
        lookalikeAddresses: [String] = [], nonceQueue: PendingNonceQueue? = nil, unsureCoins: [[String]] = [], signingWindow: SigningWindow = .immediate
    ) {
        self.walletID = walletID
        self.chain = chain
        self.asset = asset
        self.account = account
        self.destination = destination
        self.tag = tag
        self.amount = amount
        self.sendAll = sendAll
        self.feeLevel = feeLevel
        self.utxoUsage = utxoUsage
        self.knownAddresses = knownAddresses
        self.lookalikeAddresses = lookalikeAddresses
        self.nonceQueue = nonceQueue
        self.unsureCoins = unsureCoins
        self.signingWindow = signingWindow
    }
}

/// A fila local de transacoes EVM de uma conta: o que este aparelho transmitiu e a rede
/// ainda nao confirmou (auditoria 2, M1).
///
/// O app guarda, por carteira, rede e endereco, cada transacao transmitida (nonce e id)
/// ate o `status` dela dizer confirmada ou falhou, e o proximo nonce depois da ultima. O
/// motor le a rede em duas fontes e so aceita a diferenca entre elas que estas
/// transacoes explicam; sem a fila, as fontes tem de concordar exatamente.
public struct PendingNonceQueue: Sendable, Equatable {
    /// O nonce seguinte ao da ultima transacao transmitida desta conta.
    public let nextNonce: UInt64
    /// Os ids (hash) das transacoes transmitidas e ainda nao confirmadas, em ordem de
    /// nonce. Os nonces delas sao `nextNonce - pendingHashes.count` ate `nextNonce - 1`.
    public let pendingHashes: [String]

    public init(nextNonce: UInt64, pendingHashes: [String]) {
        self.nextNonce = nextNonce
        self.pendingHashes = pendingHashes
    }
}

extension PendingNonceQueue {
    /// A fila a partir das transacoes que o app anotou: so a sequencia consecutiva que
    /// termina no maior nonce, porque o contrato le os nonces como `nextNonce - count`
    /// ate `nextNonce - 1`. Um buraco quer dizer que algo antes dele ja saiu da conta de
    /// quem esta em transito. Sem entradas, nil.
    public static func trailingRun(_ entries: [(nonce: UInt64, hash: String)]) -> PendingNonceQueue? {
        let sorted = entries.sorted { $0.nonce < $1.nonce }
        guard let last = sorted.last else { return nil }
        var run = [last]
        for entry in sorted.dropLast().reversed() {
            guard entry.nonce + 1 == run[0].nonce else { break }
            run.insert(entry, at: 0)
        }
        return PendingNonceQueue(nextNonce: last.nonce + 1, pendingHashes: run.map(\.hash))
    }
}

/// O que a poda da fila de nonces tira, e o que a rede ja viu, a mesma regra no iOS e no Android
/// (terceira e quarta passadas da auditoria de 03/11/2026). O app nunca pula um nonce nem reusa o de uma
/// transacao viva:
/// - sai a transacao confirmada ou falha num bloco;
/// - a que a rede nao conhece depois do prazo de propagacao (recusada ou descartada) sai junto com toda a
///   fila acima dela, e o proximo plano reusa o nonce (so uma das duas executaria), salvo a de nonce ja
///   minerado, que sai sozinha (bug de 14/11/2026);
/// - so se pergunta pela de cima quando todas as de baixo foram vistas: uma transacao publica empilhada
///   sobre uma privada ainda nao minerada fica parada no no, sem propagar, e pareceria perdida;
/// - os 30 minutos so tiram a que a rede nao conhece; a conhecida fica ate sair num bloco;
/// - a que a rede ainda nao viu (`seen`) trava a conta inteira: o plano seguinte e recusado em vez de
///   pular o nonce dela (`NonceQueue.unseen` no iOS, `FilaDeNonces.naoVista` no Android);
/// - a de nonce abaixo do nonce minerado da conta (`included`) deixa de segurar a conta e o ativo NA HORA, sem esperar o
///   recibo nem os 30 minutos: o numero dela ja foi gasto num bloco (por ela ou por outra com o mesmo numero), nada passa
///   mais na frente dela, e o saldo e a autorizacao lidos dali em diante ja contam o que ela tirou. Ela so segue na fila
///   (ate o recibo, ou os 30 minutos) para o planejador explicar um provedor atrasado. Defeito de 08/12/2026: com um dos
///   tres operadores da Ethereum recusando por limite, o recibo nao fechava e a conta ficava presa 30 minutos por uma
///   troca que ja tinha confirmado.
public enum NonceQueuePruning {
    public struct Entry: Sendable, Equatable {
        public let nonce: UInt64
        public let hash: String
        public let sentAt: Date
        /// Saiu pela rota privada (protecao de MEV na Ethereum): os provedores so a veem num bloco.
        public let privateRoute: Bool
        /// Dois operadores ja a viram numa poda anterior: uma resposta que falha agora nao a tira em 30 minutos.
        public let wasSeen: Bool
        /// A ultima poda em que uma de baixo vista a segurou: o prazo dela conta dali, e nao do envio (decima passada).
        public let heldAt: Date?
        /// A primeira poda em que ela, ja segurada, deixou de estar: o prazo recomeca dali (decima primeira passada).
        public let releasedAt: Date?

        public init(nonce: UInt64, hash: String, sentAt: Date, privateRoute: Bool, wasSeen: Bool = false, heldAt: Date? = nil,
                    releasedAt: Date? = nil) {
            self.nonce = nonce
            self.hash = hash
            self.sentAt = sentAt
            self.privateRoute = privateRoute
            self.wasSeen = wasSeen
            self.heldAt = heldAt
            self.releasedAt = releasedAt
        }
    }

    public struct Result: Sendable, Equatable {
        /// Os hashes que saem da fila.
        public let gone: Set<String>
        /// Os que ficam e que a rede conhece agora (no mempool de um provedor).
        public let seen: Set<String>
        /// Os que ficam segurados por uma de baixo: vista agora, ou que ficou sem ser vista e por isso a de cima nem foi
        /// perguntada (decima segunda passada). Quem chama grava a hora (`heldAt`) e apaga a `releasedAt`.
        public var held: Set<String> = []
        /// Os que estavam segurados e foram soltos nesta poda: quem chama grava a hora (`releasedAt`).
        public var released: Set<String> = []
        /// Os que ficam com prova de inclusao: o nonce minerado da conta, no bloco fixado e igual em dois operadores, ja
        /// passou do nonce deles. Nao seguram mais a conta nem o ativo (`holds`); o rotulo da linha na Atividade continua
        /// esperando o recibo. Vazio quando o nonce minerado nao foi lido nesta poda (`minedRead`): quem chama mantem a
        /// marca de antes.
        public var included: Set<String> = []
        /// O nonce minerado foi lido nesta poda: `included` vale como o estado de agora (a marca de antes que nao estiver
        /// nele cai, por exemplo depois de uma reorganizacao).
        public var minedRead = false
        /// Os que saem (estao em `gone`) porque OUTRA transacao desta conta gastou o numero deles: o cancelamento por outra
        /// carteira com a mesma frase, ou uma segunda carteira com o mesmo endereco (revisao de 08/12/2026, B1). E um
        /// veredito negativo, e so sai com tudo isto: o nonce minerado da conta, no bloco fixado e igual em dois operadores
        /// de leitura, ja passou do nonce dela; nenhum recibo dela; TODOS os operadores (os do banco do disjuntor e as
        /// testemunhas de recibo tambem) responderam que nao conhecem o hash (`Sighting.unknown`, nunca com resposta
        /// parcial); o prazo de propagacao ja passou (10 minutos na rota privada); e o envio tem menos de um dia, para
        /// nenhum no ter podado o indice dela. Quem chama assenta a linha da Atividade como falha (`replacedText`). A que
        /// sai por tempo, sem essa prova, so sai da fila, como antes.
        public var replaced: Set<String> = []
        /// c-221 (auditoria, L2): os que saem so porque uma de BAIXO se perdeu (`lostFrom`, nonce acima dela), sem resposta
        /// propria: assinados, podem ainda executar quando a proxima transacao da conta ocupar o nonce que ficou vago.
        public var droppedAbove: Set<String> = []
    }

    /// O texto da linha da Atividade de uma transacao substituida (`Result.replaced`).
    public static var replacedText: String { kitText("Outra transação desta conta usou o mesmo número. Esta não entra mais.") }

    /// Ate que idade do envio a resposta "ninguem conhece o hash" prova que ele foi substituido: um dia. O indice de
    /// transacoes dos nos guarda bem mais que isso (o padrao do geth e de 2.350.000 blocos, uns 7 dias na rede de bloco
    /// mais rapido), e a linha local da Atividade tambem vive um dia.
    public static let replacedProofWindow: TimeInterval = 24 * 60 * 60

    /// Os dois modos de assentar a marca `included` de uma entrada que ficou na fila, igual no iPhone e no Android
    /// (`NonceQueue.prune`, `FilaDeNonces.podar`). Com o nonce minerado lido nesta poda, vale o de agora. Sem a leitura, a
    /// marca gravada so segue enquanto a prova de inclusao da conta ainda vale em memoria (`SendEngine.inclusionProven`,
    /// dois minutos): a marca fica em disco e o piso do bloco fixado nao, e depois de o app reabrir a marca velha soltava a
    /// conta sem piso nenhum, com o plano seguinte podendo ler o saldo de antes da transacao (B2).
    public static func includedMark(before: Bool?, hash: String, result: Result, proven: Bool) -> Bool? {
        if result.minedRead { return result.included.contains(hash) ? true : nil }
        return proven ? before : nil
    }

    /// O menor nonce da fila, para a prova de inclusao (`SendEngine.minedNonce(above:)`).
    public static func lowestNonce(_ nonces: [UInt64]) -> UInt64? { nonces.min() }

    /// A entrada segura a conta e o ativo? A que tem prova de inclusao nao segura mais. A mesma pergunta no iPhone e no
    /// Android (`NonceQueue`, `FilaDeNonces`).
    public static func holds(included: Bool?) -> Bool { included != true }

    /// Pendente ha mais que isto, e desconhecida da rede: descartada, ou o relay desistiu.
    public static let staleAfter: TimeInterval = 30 * 60

    /// A que dois operadores ja viram e que agora so um conhece (ou faltou resposta): fica ate isto. E um limite
    /// escolhido, e nao uma regra da rede (a transacao executavel parada pela taxa nao expira por tempo no geth): o
    /// bastante para os provedores que falharam voltarem, sem prender a conta para sempre por um provedor fora do
    /// ar. Antes saia em 30 minutos numa poda so, e o plano seguinte pulava ou reusava o nonce de uma transacao viva
    /// (sexta passada de 03/11/2026).
    public static let seenStaleAfter: TimeInterval = 3 * 60 * 60

    /// Ate quando a rede pode ainda nao conhecer a transacao: a publica aparece nos provedores em segundos;
    /// a da rota privada so aparece num bloco, e os relays desistem depois de uns 25 blocos.
    public static func grace(privateRoute: Bool) -> TimeInterval { privateRoute ? 10 * 60 : 30 }

    /// `settled`: a rede ja confirmou ou recusou num bloco. `known`: o que a rede diz da transacao. Vista so com
    /// dois operadores (`seen`); a que so um conhece, ou sem resposta, fica sem contar como vista e, depois dos
    /// 30 minutos, segue a regra da desconhecida (quinta passada da auditoria de 03/11/2026). `minedNonce`: quantas
    /// transacoes da conta ja entraram num bloco (`EVMReader.minedNonce`); a entrada abaixo dele sai sem perguntar mais.
    public static func pruned(_ entries: [Entry], now: Date = Date(), minedNonce: UInt64? = nil, settled: @Sendable (Entry) async -> Bool,
                              known: @Sendable (Entry) async -> EVMReader.Sighting?) async -> Result {
        var gone = Set<String>()
        var seen = Set<String>()
        var held = Set<String>()
        var released = Set<String>()
        var included = Set<String>()
        var replaced = Set<String>()
        var lowerSeen = true
        var lostFrom: UInt64?
        // O prazo mais tarde das de baixo que ficam, como instante (o "Enviar de novo" refaz a hora do envio da de
        // baixo): a de cima nao perguntada nunca sai por tempo antes delas. Saindo antes, a fila dava o nonce dela como
        // o proximo quando a de baixo voltasse, com ela viva (oitava e nona passadas de 03/11/2026).
        var lowerDeadline = Date.distantPast
        for entry in entries.sorted(by: { $0.nonce < $1.nonce }) {
            // Nonce ja gasto num bloco, por ela ou por outra com o mesmo nonce (a mesma frase em outro aparelho): nenhuma
            // transacao com ele entra de novo. O recibo da antiga pode nao existir mais nos provedores (a publicnode o
            // apaga depois de uns 2 dias), e ela ficava vista e presa para sempre (bug de 14/11/2026). So depois de 30
            // minutos: o recibo nunca some antes disso, e o prazo cobre a reorganizacao e o par que infla o nonce contra
            // um honesto (revisao de seguranca de 14/11/2026).
            if let minedNonce, entry.nonce < minedNonce, now.timeIntervalSince(entry.sentAt) > staleAfter {
                gone.insert(entry.hash)
                // Sai de qualquer jeito. Substituida (a linha da Atividade vira falha) so com a prova inteira: sem recibo,
                // todos os operadores sem o hash, e nova o bastante para nenhum indice a ter podado. Antes a linha ficava
                // "Pendente" ate um dia (B1).
                if now.timeIntervalSince(entry.sentAt) <= replacedProofWindow, !(await settled(entry)), await known(entry) == .unknown {
                    replaced.insert(entry.hash)
                }
                continue
            }
            // Abaixo do nonce minerado e ainda nova: prova de inclusao. Deixa de segurar na hora (`included`); sai com o
            // recibo (a linha da Atividade ganha o rotulo) ou, sem ele, nos 30 minutos de cima. Nao conta como "de baixo
            // esperando": as de cima seguem a regra delas, porque o numero de baixo ja foi usado. O pior caso de uma prova
            // errada (reorganizacao mais funda que o recuo do bloco fixado, ou os dois operadores sorteados inflando o nonce)
            // e a transacao seguinte reverter e custar a taxa, ou esperar a de baixo: o numero da conta nao deixa as duas
            // sairem no lugar uma da outra, e nenhum rotulo de "falhou" sai daqui.
            if let minedNonce, entry.nonce < minedNonce {
                // Sumiu da rede com o nonce ja gasto por outra transacao (a mesma frase em outro aparelho): sai sozinha, e as
                // de cima seguem validas (revisao de seguranca de 14/11/2026).
                let lost = now.timeIntervalSince(entry.sentAt) > grace(privateRoute: entry.privateRoute)
                if await settled(entry) {
                    gone.insert(entry.hash)
                } else if lost, await known(entry) == .unknown {
                    gone.insert(entry.hash)
                    replaced.insert(entry.hash)
                } else {
                    included.insert(entry.hash)
                }
                continue
            }
            if await settled(entry) {
                gone.insert(entry.hash)
                continue
            }
            guard lostFrom == nil else { continue }
            let age = now.timeIntervalSince(entry.sentAt)
            let answer = lowerSeen ? await known(entry) : nil
            if answer == .seen {
                seen.insert(entry.hash)
                // Vista agora: fica ate sair num bloco, e a de cima nao sai por tempo enquanto ela estiver na rede
                // (nona passada da auditoria de 03/11/2026).
                lowerDeadline = .distantFuture
                continue
            }
            // O prazo conta do envio, da ultima poda em que uma de baixo vista a segurou, ou da poda em que foi solta:
            // confirmada a de baixo, a de cima nao sai na mesma poda por um prazo que ja tinha passado enquanto esperava
            // (decima passada), nem quando a poda que a solta vem horas depois, com o app fechado (decima primeira).
            let soltaAgora = entry.heldAt != nil && entry.releasedAt == nil && lowerDeadline != .distantFuture
            let base = soltaAgora ? now : max(entry.sentAt, entry.heldAt ?? entry.sentAt, entry.releasedAt ?? entry.sentAt)
            let deadline = max(base.addingTimeInterval(entry.wasSeen ? seenStaleAfter : staleAfter), lowerDeadline)
            if lowerSeen, answer == .unknown, age > grace(privateRoute: entry.privateRoute) {
                lostFrom = entry.nonce
            } else if now > deadline {
                lostFrom = entry.nonce
            } else if lowerDeadline == .distantFuture || !lowerSeen {
                // Segurada por uma de baixo vista agora, ou nao perguntada porque uma de baixo ficou: o prazo dela recomeca
                // quando for solta. Antes, a nao perguntada corria o prazo proprio enquanto esperava, e saia na mesma poda
                // em que a de baixo confirmava (decima segunda passada da auditoria de 03/11/2026).
                held.insert(entry.hash)
            } else if soltaAgora {
                released.insert(entry.hash)
            }
            lowerDeadline = deadline
            lowerSeen = false
        }
        var droppedAbove = Set<String>()
        if let lostFrom {
            droppedAbove = Set(entries.filter { $0.nonce > lostFrom }.map(\.hash)).subtracting(gone)
            gone.formUnion(entries.filter { $0.nonce >= lostFrom }.map(\.hash))
        }
        var result = Result(gone: gone, seen: seen.subtracting(gone))
        result.droppedAbove = droppedAbove
        result.held = held.subtracting(gone)
        result.released = released.subtracting(gone)
        result.included = included.subtracting(gone)
        result.minedRead = minedNonce != nil
        result.replaced = replaced.intersection(gone)
        return result
    }
}

/// O que a rede diz de uma transacao deste aparelho (`SendEngine.lookup`).
public enum SendLookup: Sendable, Equatable {
    /// Ninguem respondeu (rede fora do ar, provedor que falha, aparelho sem conexao), ou ainda nao da para concluir.
    case noAnswer
    /// As fontes responderam, e nenhuma conhece a transacao.
    case notFound
    /// A rede conhece a transacao, ainda sem resultado final: na fila, ou vista por uma fonte so.
    case seen
    /// Final, com sucesso.
    case confirmed
    /// Final, e nada saiu: entrou e falhou, ou venceu sem entrar, com a prova que cada motor exige (duas fontes ou todas).
    case failed(reason: String)
    /// Final na rede, mas sem prova de que o envio saiu ou nao (o numero da conta foi usado; o resultado veio de uma fonte
    /// so): deixa de segurar a conta, e a linha fica pendente com o texto do motor, que manda conferir. Nunca "falhou".
    case seenUnclear(note: String)
    /// Assinado e ainda valido na rede, sem prazo: a Solana pela Escalibur Cold, com o nonce duravel da Escalibur ainda no
    /// valor que a transacao usa. Pode entrar a qualquer hora e so deixa de valer quando outro envio da conta avancar o
    /// nonce. Nao segura a conta (o proximo envio e o que o anula), fica em "Pendentes" com a nota do motor e nunca sai por
    /// idade.
    case stillValid(note: String)
    /// Nao ha a quem perguntar (rede que esta versao nao conhece mais, registro antigo sem o que o motor precisa): so o
    /// tempo desde o envio decide.
    case unknowable

    /// O estado de um leitor de duas fontes. `failure` da o texto da tela para o codigo da rede.
    init(_ status: TransactionStatus, failure: (String) -> String) {
        switch status {
        case .notFound: self = .notFound
        case .pending: self = .seen
        case .confirmed: self = .confirmed
        case .failed(let reason): self = .failed(reason: failure(reason))
        }
    }

    /// O que todos os donos dizem depois de os dois sorteados nao conhecerem a transacao (`TransactionPresence`): um que
    /// conheca basta para "vista"; "nao encontrada" so com todos respondendo sem conhecer; a leitura que falhou (nil) e o
    /// resto ficam sem resposta, que nunca solta a conta.
    init(_ presence: TransactionPresence?) {
        switch presence {
        case .known: self = .seen
        case .unknown: self = .notFound
        case .unclear, nil: self = .noAnswer
        }
    }
}

/// O prazo de uma transacao assinada, gravado com o registro do envio ou da troca sem resposta antes de os bytes sairem
/// (`SendEngine.unsureBound`, c-214). Enquanto a transacao ainda pode entrar, a conta fica segura (o que impede pagar ou trocar
/// duas vezes); depois do prazo, o motor prova pela rede que ela nao entrou e o registro sai, sem relogio do aparelho na
/// prova:
/// - Solana: a altura de bloco finalizada de dois provedores alem da ultima altura do blockhash, o blockhash sem valer nos
///   donos e o historico sem a assinatura (`SolanaTransfers.confirmation`);
/// - XRP Ledger: o `tx` de todos os donos, com a busca completa ate o `LastLedgerSequence`, sem a transacao;
/// - Stellar: o fechamento do ultimo ledger das duas Horizons alem do `maxTime`, lido antes da transacao, e as duas sem ela.
public struct UnsureBound: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Solana: `last` e a ultima altura de bloco em que o blockhash vale.
        case solanaBlockHeight
        /// XRP Ledger: `last` e o `LastLedgerSequence` da transacao (da oferta, na troca com linha de confianca antes).
        case xrplLedger
        /// Stellar: `last` e o `maxTime` da transacao, em segundos Unix.
        case stellarCloseTime
    }

    public let kind: Kind
    public let last: UInt64
    /// Solana: o blockhash dos bytes assinados (base58), que o `isBlockhashValid` dos donos confirma vencido.
    public let blockhash: String?
    /// Solana: o slot em que o blockhash foi lido para o plano (`SolanaNetworkReader.readSlot`). Sem ele, nenhum "nao vale"
    /// conta, e o registro fica na regra de antes.
    public let readSlot: UInt64?
    /// Desde quando o aparelho conhece este prazo, pelo relogio dele. Na Solana, o piso do "venceu" conta daqui.
    public let knownSince: Date
    /// Ate quando, pelo relogio do aparelho, a transacao ainda pode entrar, com a folga da prova. So para o texto da tela, que
    /// diz quanto falta (`UnsureBlockText`): a prova nunca le o relogio.
    public let expectedBy: Date

    public init(kind: Kind, last: UInt64, blockhash: String? = nil, readSlot: UInt64? = nil, knownSince: Date, expectedBy: Date) {
        self.kind = kind
        self.last = last
        self.blockhash = blockhash
        self.readSlot = readSlot
        self.knownSince = knownSince
        self.expectedBy = expectedBy
    }
}

/// Um envio deste aparelho, fora da EVM, transmitido sem resposta certa da rede (pentest de 17/11/2026, achado antigo).
/// Fica nos metadados cifrados, gravado antes de os bytes sairem e tirado quando a transmissao responde: o envio que
/// ficou sem resposta nao some com a tela (o travar, a carteira fechada, o app morto pelo sistema), a Atividade segue
/// mostrando a linha, e a conta nao monta outro envio por cima dele antes de a rede dizer se saiu. Antes, fechar a
/// tela apagava o unico rastro, e o dono podia pagar duas vezes. Na EVM a fila de nonces ja faz esse papel.
/// Sem os bytes assinados: so o que a rede mostra publicamente, como o cache do historico.
public struct UnsureSend: Codable, Equatable, Sendable {
    public let wallet: UUID
    public let chainID: String
    /// A conta que enviou.
    public let address: String
    /// O id calculado dos bytes assinados, o mesmo que o explorador entende.
    public let hash: String
    /// Quando os bytes sairam pela ultima vez: transmitir de novo os mesmos bytes refaz a hora e as marcas.
    public var sentAt: Date
    public let asset: Asset
    public let amount: BigUInt
    public let recipient: String?
    /// A rede ja conheceu a transacao (`SendLookup.seen`): o envio saiu, deixa de segurar a conta e espera um bloco.
    public var seen: Bool?
    /// A primeira vez que a rede respondeu que nao conhece a transacao: o prazo conta daqui, nunca da hora do envio.
    public var unseenSince: Date?
    /// O que o motor disse quando a resposta nao prova se o envio saiu (`SendLookup.seenUnclear`), para a linha da Atividade.
    public var note: String?
    /// O que o motor da rede guardou para perguntar pela transacao depois de o app reabrir (`SendEngine.unsureContext`): na
    /// Polkadot, o numero da transacao na conta e a era. So ele le.
    public let context: String?
    /// Redes UTXO: a rede disse que nao conhece o envio, ou ele passou do teto na fila, sem prova de que nao sai. Quem recebeu
    /// os bytes pode transmiti-los depois, e no Bitcoin a transacao nao vence: o registro deixa de segurar a conta e de
    /// aparecer na Atividade, e vira a marca que obriga o proximo envio da conta a gastar uma das mesmas moedas
    /// (rodada da revisao de seguranca de 19/11/2026).
    public var coinsHeld: Bool?
    /// A troca imediata fora da EVM (`UnsureSends.swap`): o ativo comprado, para a linha de "Pendentes" ser a da troca
    /// ("Troca · SOL por USDC"), sem valor recebido (so a rede diz quanto entrou). nil no envio e nos registros de antes.
    /// `asset` e `amount` sao o que a troca vende, e `recipient` fica nil: o comprado volta para a propria conta.
    public let bought: Asset?
    /// O prazo da transacao assinada, gravado antes de os bytes sairem (`SendEngine.unsureBound`, c-214). Solana, XRP Ledger e
    /// Stellar: o motor prova pela rede que ela nao entra mais, e o registro sai sem a espera de 30 minutos. nil nas outras
    /// redes e nos registros de antes, que seguem a regra de antes. Transmitir de novo os mesmos bytes nao refaz o prazo.
    public var bound: UnsureBound?

    public init(wallet: UUID, chainID: String, address: String, hash: String, sentAt: Date, asset: Asset, amount: BigUInt, recipient: String?,
                seen: Bool? = nil, unseenSince: Date? = nil, note: String? = nil, context: String? = nil, coinsHeld: Bool? = nil,
                bought: Asset? = nil, bound: UnsureBound? = nil) {
        self.wallet = wallet
        self.chainID = chainID
        self.address = address
        self.hash = hash
        self.sentAt = sentAt
        self.asset = asset
        self.amount = amount
        self.recipient = recipient
        self.seen = seen
        self.unseenSince = unseenSince
        self.note = note
        self.context = context
        self.coinsHeld = coinsHeld
        self.bought = bought
        self.bound = bound
    }

    /// A linha de "Pendentes" da Atividade, com o mesmo id da linha de um envio que saiu. `unanswered`: a nota enquanto a
    /// rede nao diz nada. A que a rede ja conhece vai sem nota, como qualquer envio esperando confirmacao. A da troca vai como
    /// troca, com o ativo comprado e sem o valor recebido.
    public func entry(unanswered: String?) -> ActivityEntry {
        ActivityEntry(id: "enviado-\(chainID)-\(hash)", chainID: chainID, direction: bought == nil ? .sent : .swap, asset: asset, amount: amount,
                      counterparty: recipient, date: sentAt, status: .pending(note ?? (seen == true ? nil : unanswered)), fee: nil, hash: hash,
                      suspicious: false, receivedAsset: bought)
    }
}

/// A regra dos envios sem resposta, a mesma no iOS e no Android.
public enum UnsureSends {
    /// Depois de a rede responder que nao conhece a transacao, por quanto tempo o registro ainda fica: o mesmo prazo da
    /// transacao EVM que a rede nao conhece (`NonceQueuePruning.staleAfter`). A validade da transacao e de 1 a 15 minutos em
    /// quase todas as redes daqui, e o motor responde "venceu" com prova. Na NEAR (86.400 blocos) e na Sui (a epoca) ela vale
    /// por horas, e no Bitcoin nao vence: ali o que impede os dois envios de sair e o nonce da conta, o objeto de gas e, no
    /// Bitcoin, a fila que as duas fontes veem.
    public static let staleAfter: TimeInterval = NonceQueuePruning.staleAfter

    /// A linha do envio que a rede fechou sem prova (`SendLookup.seenUnclear`): fica um dia, como a linha de qualquer envio
    /// feito aqui que a leitura da rede ainda nao trouxe.
    public static let unclearKept: TimeInterval = 24 * 3600

    /// O teto de qualquer registro. E o prazo em que um no do Bitcoin tira da fila a transacao parada (336 horas, o padrao
    /// do Bitcoin Core): passou disso, "na fila" ou "sem resposta" e defeito de um provedor ou do motor, e a conta nao fica
    /// presa para sempre por ele.
    public static let longestKept: TimeInterval = 14 * 24 * 3600

    /// O prefixo do `context` das redes UTXO: as moedas que o envio gasta, "utxo:txid:vout,txid:vout".
    public static let coinsPrefix = "utxo:"

    /// Por quanto tempo a marca das moedas fica, contado do envio. A transacao do Bitcoin nao vence, e quem guardou os bytes
    /// pode transmiti-los a qualquer hora enquanto as moedas nao forem gastas; a marca so obriga o proximo envio a gastar uma
    /// delas e some quando um envio que gasta uma delas sai. O teto so evita lista sem fim numa conta que nunca mais envia.
    public static let coinsKept: TimeInterval = 180 * 24 * 3600

    public enum Step: Sendable, Equatable {
        /// Fica, talvez com marcas novas (vista, a hora da primeira resposta "nao conhece", a nota do motor).
        case keep(UnsureSend)
        /// Confirmado: vira envio feito.
        case sent
        /// Sai sem ter saido, ou sem a rede provar que saiu. `reason`: o que o motor disse, quando disse.
        case dropped(reason: String?)
    }

    /// O que fazer com um registro, dada a resposta da rede.
    /// - Sem resposta: nada muda. O aparelho sem conexao, ou o provedor fora do ar, nunca libera a conta sozinho (revisao de
    ///   seguranca, 17/11/2026: antes o prazo contava da hora do envio, e 30 minutos sem rede soltavam a conta sem ninguem ter
    ///   perguntado nada).
    /// - A rede nao conhece: o prazo comeca na primeira resposta dessas, e o registro so sai numa resposta igual depois dele.
    /// - A rede conhece: o envio saiu. Deixa de segurar a conta e segue em "Pendentes" ate confirmar (uma transacao de
    ///   Bitcoin espera horas na fila, e sumir dali levava a enviar de novo).
    /// - Redes UTXO: o que sairia sem prova (a rede nao conhece, ou o teto) vira a marca das moedas (`coinsHeld`), que nao
    ///   segura a conta nem aparece na Atividade, e obriga o proximo envio a gastar uma das mesmas moedas: se quem recebeu os
    ///   bytes os transmitir depois, so um dos dois envios confirma (rodada da revisao de seguranca de 19/11/2026).
    public static func step(_ record: UnsureSend, lookup: SendLookup, now: Date = Date()) -> Step {
        if record.coinsHeld == true {
            if case .confirmed = lookup { return .sent }
            return abs(now.timeIntervalSince(record.sentAt)) > coinsKept ? .dropped(reason: nil) : .keep(record)
        }
        let next = plainStep(record, lookup: lookup, now: now)
        guard case .dropped(reason: nil) = next, !coins(of: record).isEmpty else { return next }
        var mark = record
        mark.coinsHeld = true
        mark.seen = nil
        mark.unseenSince = nil
        mark.note = nil
        return .keep(mark)
    }

    private static func plainStep(_ record: UnsureSend, lookup: SendLookup, now: Date) -> Step {
        switch lookup {
        case .confirmed: return .sent
        case .failed(let reason): return .dropped(reason: reason)
        case .stillValid(let note):
            // Antes de qualquer conta de idade: enquanto a rede mostra o envio valido, o registro fica (nem `staleAfter` nem
            // `longestKept`), sem segurar a conta.
            var next = record
            next.seen = true
            next.unseenSince = nil
            next.note = note
            return .keep(next)
        default: break
        }
        // A distancia ate a hora do envio nos dois sentidos: o relogio do aparelho pode ter andado para tras.
        let age = abs(now.timeIntervalSince(record.sentAt))
        guard age <= longestKept else { return .dropped(reason: nil) }
        var next = record
        switch lookup {
        case .confirmed, .failed, .stillValid, .noAnswer:
            return .keep(record)
        case .seen:
            next.seen = true
            next.unseenSince = nil
            next.note = nil
            return .keep(next)
        case .notFound:
            // A primeira resposta "nao conhece", ou a hora dela ficou a frente do relogio (ele andou para tras): conta daqui.
            guard let since = record.unseenSince, since <= now.addingTimeInterval(60) else {
                next.unseenSince = now
                return .keep(next)
            }
            return now.timeIntervalSince(since) > staleAfter ? .dropped(reason: nil) : .keep(record)
        case .seenUnclear(let note):
            guard age <= unclearKept else { return .dropped(reason: nil) }
            next.seen = true
            next.unseenSince = nil
            next.note = note
            return .keep(next)
        case .unknowable:
            return age > staleAfter ? .dropped(reason: nil) : .keep(record)
        }
    }

    /// O registro segura o envio seguinte da conta enquanto a rede nao disse se o envio saiu.
    public static func blocks(_ record: UnsureSend) -> Bool { record.seen != true && record.coinsHeld != true }

    /// O registro aparece em "Pendentes": a marca das moedas, nao.
    public static func shown(_ record: UnsureSend) -> Bool { record.coinsHeld != true }

    /// As moedas que o envio gasta ("txid:vout"), do `context` das redes UTXO; vazio nas outras.
    public static func coins(of record: UnsureSend) -> [String] {
        guard let context = record.context, context.hasPrefix(coinsPrefix) else { return [] }
        return context.dropFirst(coinsPrefix.count).split(separator: ",").map(String.init).filter { !$0.isEmpty }
    }

    /// Os grupos de moedas que o proximo envio desta conta tem de reaproveitar: um por marca (`SendRequest.unsureCoins`).
    public static func coinsToSpend(in list: [UnsureSend], wallet: UUID, chainID: String, address: String) -> [[String]] {
        list.filter { $0.wallet == wallet && $0.chainID == chainID && $0.address == address && $0.coinsHeld == true }
            .map(coins(of:)).filter { !$0.isEmpty }
    }

    static func same(_ a: String, _ b: String) -> Bool { a.lowercased() == b.lowercased() }

    /// A lista com este envio anotado. O mesmo id de novo (transmitir de novo os mesmos bytes) refaz a hora e as marcas, mas
    /// nao o prazo (`bound`): os bytes sao os mesmos, e o prazo de antes segue valendo, com a hora em que o aparelho o conheceu.
    public static func recording(_ send: UnsureSend, in list: [UnsureSend]) -> [UnsureSend] {
        let isSame: (UnsureSend) -> Bool = { $0.wallet == send.wallet && $0.chainID == send.chainID && same($0.hash, send.hash) }
        var send = send
        if let earlier = list.first(where: isSame)?.bound { send.bound = earlier }
        return list.filter { !isSame($0) } + [send]
    }

    /// A lista sem o envio com este id nesta carteira e nesta rede (a transmissao respondeu, ou a rede confirmou). As marcas
    /// cujas moedas este envio gasta saem junto: o envio que saiu disputa a moeda com o antigo, e so um dos dois confirma.
    public static func removing(hash: String, wallet: UUID, chainID: String, from list: [UnsureSend]) -> [UnsureSend] {
        let spent = Set(list.filter { $0.wallet == wallet && $0.chainID == chainID && same($0.hash, hash) && $0.coinsHeld != true }
            .flatMap(coins(of:)).map { $0.lowercased() })
        return list.filter { record in
            guard record.wallet == wallet, record.chainID == chainID else { return true }
            if same(record.hash, hash) { return false }
            return !(record.coinsHeld == true && coins(of: record).contains { spent.contains($0.lowercased()) })
        }
    }

    /// Os envios desta conta nesta rede que ainda seguram o seguinte.
    public static func pending(in list: [UnsureSend], wallet: UUID, chainID: String, address: String) -> [UnsureSend] {
        list.filter { $0.wallet == wallet && $0.chainID == chainID && $0.address == address && blocks($0) }
    }

    /// c-218: os que seguram o proximo ENVIO da conta: so os envios. A troca sem resposta nunca segura nada (nem outra troca,
    /// nem um envio): regra do dono de 19/12/2026, "troca nunca e bloqueada"; ela vira um aviso (`UnsureWarningText`).
    public static func holdingSends(in list: [UnsureSend], wallet: UUID, chainID: String, address: String) -> [UnsureSend] {
        pending(in: list, wallet: wallet, chainID: chainID, address: address).filter { $0.bought == nil }
    }

    /// O registro so existe fora da EVM: la a fila de nonces segura a conta, com a regra dela.
    public static func applies(to chain: Chain) -> Bool { chain.family != .evm }

    /// O registro da troca imediata fora da EVM, gravado antes de os bytes sairem, como o do envio (caca de bugs de
    /// 19/12/2026): sem ele, a troca que ficou sem resposta nao deixava rastro, e o dono montava e assinava outra. Na Solana
    /// nao ha numero de sequencia, e a primeira vale ate o blockhash vencer; no XRP Ledger e na Stellar o numero da conta ja
    /// andou quando a primeira entrou num ledger (segundos depois), e a segunda, com o numero seguinte, entra tambem.
    /// O id e o da ultima transacao assinada, a da troca: a linha de confianca antes dela (XRP Ledger) nao troca nada, e a
    /// troca so sai depois de ela ser aceita. nil na EVM (a fila de nonces ja segura a conta) e sem transacao assinada.
    public static func swap(wallet: UUID, chain: Chain, address: String, signed: [SignedTransaction], sold: Asset, amount: BigUInt,
                            bought: Asset, context: String?, bound: UnsureBound? = nil, now: Date = Date()) -> UnsureSend? {
        guard applies(to: chain), let hash = signed.last?.id, !hash.isEmpty else { return nil }
        return UnsureSend(wallet: wallet, chainID: chain.id, address: address, hash: hash, sentAt: now, asset: sold, amount: amount,
                          recipient: nil, context: context, bought: bought, bound: bound)
    }
}

/// O texto da tela quando um envio sem resposta segura o proximo envio da conta (c-214), o mesmo no iOS e no Android. Com o
/// prazo gravado (`UnsureBound`), diz a verdade de agora: a transacao ainda pode entrar por mais uns minutos, e o app libera
/// sozinho quando a rede confirmar ou o prazo passar. O registro sem prazo (os de antes, as outras redes) segue com o texto de
/// antes, que e o que vale para ele. c-218: so o envio segura (`UnsureSends.holdingSends`); a troca nunca, e os textos do
/// bloqueio da troca sairam.
public enum UnsureBlockText {
    /// c-215: por quanto tempo a tela confere sozinha com o aviso aberto (no ritmo do `QueueWatchPace`). Depois disso o aviso
    /// fica, e a proxima tentativa do dono confere de novo: a tela esquecida aberta nao pergunta a rede para sempre.
    public static let watchLimit: TimeInterval = 3_600

    /// A primeira frase, a mesma em todo texto deste bloqueio: a tela reconhece o aviso por ela (`isBlockText`). A da troca e a
    /// primeira frase do aviso (`UnsureWarningText`) do registro sem prazo.
    static var swapLead: String { kitText("Uma troca anterior desta conta ficou sem resposta da rede.") }
    static var sendLead: String { kitText("Um envio anterior desta conta ficou sem resposta da rede.") }

    static var legacySend: String {
        kitText("Um envio anterior desta conta ficou sem resposta da rede, e ainda não dá para saber se ele saiu. Para você não pagar duas vezes, o próximo envio espera a rede dizer o que houve com ele. Se a rede responder que não conhece esse envio, o app libera 30 minutos depois. Ele aparece em Pendentes, na Atividade.")
    }

    /// Os minutos que a tela mostra para o que falta: arredondado para cima, e nil quando a estimativa ja passou (a prova ainda
    /// nao fechou: a folga da rede, ou a rede sem responder).
    public static func minutesLeft(_ pending: [UnsureSend], now: Date = Date()) -> Int? {
        let ends = pending.compactMap { $0.bound?.expectedBy }
        guard let end = ends.max() else { return nil }
        let left = end.timeIntervalSince(now)
        guard left > 0 else { return nil }
        return max(1, Int((left / 60).rounded(.up)))
    }

    /// O texto para os envios que seguram o proximo envio (`UnsureSends.holdingSends`), ou nil sem nenhum. c-218: os registros
    /// de troca nao entram (passados por engano, sao ignorados): troca nunca segura.
    public static func text(_ pending: [UnsureSend], now: Date = Date()) -> String? {
        let sends = pending.filter { $0.bought == nil }
        guard !sends.isEmpty else { return nil }
        // Algum sem prazo: a regra de antes vale para ele, e o texto de antes e o verdadeiro.
        guard sends.allSatisfy({ $0.bound != nil }) else { return legacySend }
        let tail: String
        switch minutesLeft(sends, now: now) {
        case 1?:
            tail = kitText("Ele ainda pode entrar por cerca de 1 minuto; assim que a rede confirmar ou esse prazo passar, o app libera sozinho.")
        case let minutes?:
            tail = kitText("Ele ainda pode entrar por cerca de \(minutes) minutos; assim que a rede confirmar ou esse prazo passar, o app libera sozinho.")
        case nil:
            tail = kitText("O prazo para ele entrar já deve ter passado. O app está conferindo na rede e libera sozinho assim que a rede responder.")
        }
        return sendLead + " " + tail
    }

    /// O texto e um aviso deste bloqueio (o de agora ou o de antes): a tela que o mostra confere sozinha e o troca ou apaga.
    public static func isBlockText(_ text: String) -> Bool {
        text.hasPrefix(sendLead) || text == legacySend
    }
}

/// c-218: o aviso, que nao bloqueia nada nem pede marca, quando a conta tem uma troca ou um envio sem resposta da rede que ainda
/// pode entrar (regra do dono de 19/12/2026: "troca nunca e bloqueada"). Na troca, qualquer registro da conta; no envio, so os
/// de troca (o de envio segura o envio, `UnsureBlockText`). O mesmo no iOS e no Android; a tela o mostra em cautela, e ele some
/// quando o registro sai.
/// c-220, regra do dono de 19/12/2026, tambem na EVM: a troca a mercado nunca e bloqueada nem espera pela fila de nonces deste
/// aparelho. Em vez do bloqueio, o aviso em cautela, igual no iOS e no Android, com a consequencia de seguir:
/// - `unseen`: uma transacao anterior que a rede ainda nao viu. O planejador da a troca o nonce seguinte ao dela (nunca o
///   dela), e a troca so executa depois dela; se ela nunca entrar, a troca nao sai, ou sai bem mais tarde quando outra
///   transacao ocupar aquele nonce, valendo so o minimo a receber (a maioria das rotas nao tem prazo na calldata);
/// - `inFlight`: uma anterior que tira o mesmo ativo (na moeda da rede, qualquer uma: toda transacao paga a taxa nela) ainda
///   nao confirmou: o saldo lido ainda conta o que ela vai tirar, e a troca pode reverter cobrando a taxa.
/// c-221 (auditoria, L2): a troca a mercado EVM de uma rota sem prazo na cadeia que a poda da fila tirou porque uma transacao
/// de baixo se perdeu (`NonceQueuePruning.Result.droppedAbove`). Ela continua assinada: quando a proxima transacao da conta
/// ocupar o nonce vago, ela pode executar, valendo so o minimo a receber. A marca fica nos metadados cifrados (opcional, os de
/// antes abrem sem ela) por `window`, ou ate o hash dela aparecer minerado; enquanto fica, o formulario da troca e o valor do
/// envio desta conta mostram o aviso em cautela. Nunca bloqueia nada. Igual no iOS e no Android.
public struct StuckSwap: Codable, Sendable, Equatable {
    public let wallet: UUID
    public let chainID: String
    public let address: String
    public let hash: String
    public let at: Date

    public init(wallet: UUID, chainID: String, address: String, hash: String, at: Date) {
        self.wallet = wallet
        self.chainID = chainID
        self.address = address
        self.hash = hash
        self.at = at
    }
}

public enum StuckSwaps {
    /// Quanto o aviso fica: umas tres horas (o tempo que um no costuma guardar a transacao com nonce a frente).
    public static let window: TimeInterval = 3 * 60 * 60

    public static var text: String {
        kitText("Uma troca antiga desta conta ficou presa e ainda pode ser executada quando a próxima transação sair, garantindo só o mínimo a receber dela.")
    }

    /// A lista com as marcas novas, sem as vencidas nem as repetidas; nil quando vazia.
    public static func adding(_ new: [StuckSwap], to list: [StuckSwap]?, now: Date = Date()) -> [StuckSwap]? {
        var all = live(list ?? [], now: now)
        for marker in new where !all.contains(where: { $0.wallet == marker.wallet && $0.chainID == marker.chainID && same($0.hash, marker.hash) }) {
            all.append(marker)
        }
        return all.isEmpty ? nil : all
    }

    /// As que ainda valem (dentro da janela; a de hora a frente do relogio tambem sai depois da janela contada dela).
    public static func live(_ list: [StuckSwap], now: Date = Date()) -> [StuckSwap] {
        list.filter { abs(now.timeIntervalSince($0.at)) < window }
    }

    /// As marcas vivas desta conta.
    public static func of(_ list: [StuckSwap]?, wallet: UUID, chainID: String, address: String, now: Date = Date()) -> [StuckSwap] {
        live(list ?? [], now: now).filter { $0.wallet == wallet && $0.chainID == chainID && same($0.address, address) }
    }

    /// O aviso desta conta, ou nil.
    public static func warning(_ list: [StuckSwap]?, wallet: UUID, chainID: String, address: String, now: Date = Date()) -> String? {
        of(list, wallet: wallet, chainID: chainID, address: address, now: now).isEmpty ? nil : text
    }

    /// A lista sem as marcas destes hashes (vistos minerados) e sem as vencidas; nil quando vazia.
    public static func removing(_ hashes: Set<String>, from list: [StuckSwap]?, now: Date = Date()) -> [StuckSwap]? {
        let left = live(list ?? [], now: now).filter { marker in !hashes.contains { same($0, marker.hash) } }
        return left.isEmpty ? nil : left
    }

    static func same(_ a: String, _ b: String) -> Bool { a.lowercased() == b.lowercased() }
}

public enum EVMQueueWarningText {
    public static func text(unseen: Bool, inFlight: (symbol: String, native: Bool)?) -> String? {
        if unseen {
            return kitText("Uma transação anterior desta conta ainda não apareceu na rede. Se você trocar agora, esta troca fica na fila atrás dela e só sai depois dela: pode demorar, não sair, ou sair bem mais tarde, garantindo só o mínimo a receber.")
        }
        guard let inFlight else { return nil }
        if inFlight.native {
            return kitText("Uma transação anterior desta conta ainda não confirmou e ainda vai gastar \(inFlight.symbol), pelo menos a taxa. Se você trocar agora, esta troca pode falhar na rede e ainda assim cobrar a taxa.")
        }
        return kitText("Uma transação anterior desta conta com \(inFlight.symbol) ainda não confirmou. Se você trocar agora, esta troca pode falhar na rede e ainda assim cobrar a taxa.")
    }
}

public enum UnsureWarningText {
    /// O que o dono vai fazer agora.
    public enum Action: Sendable { case swap, send }

    public static func text(_ pending: [UnsureSend], action: Action, now: Date = Date()) -> String? {
        let records = action == .send ? pending.filter { $0.bought != nil } : pending
        guard !records.isEmpty else { return nil }
        let swap = records.contains { $0.bought != nil }
        let first: String
        if records.allSatisfy({ $0.bound != nil }) {
            switch (UnsureBlockText.minutesLeft(records, now: now), swap) {
            case (1?, true):
                first = kitText("Uma troca anterior desta conta ficou sem resposta da rede e ainda pode entrar por cerca de 1 minuto.")
            case (let minutes?, true):
                first = kitText("Uma troca anterior desta conta ficou sem resposta da rede e ainda pode entrar por cerca de \(minutes) minutos.")
            case (nil, true):
                first = UnsureBlockText.swapLead + " " + kitText("O app ainda está conferindo se ela entrou.")
            case (1?, false):
                first = kitText("Um envio anterior desta conta ficou sem resposta da rede e ainda pode entrar por cerca de 1 minuto.")
            case (let minutes?, false):
                first = kitText("Um envio anterior desta conta ficou sem resposta da rede e ainda pode entrar por cerca de \(minutes) minutos.")
            case (nil, false):
                first = UnsureBlockText.sendLead + " " + kitText("O app ainda está conferindo se ele entrou.")
            }
        } else {
            // Sem prazo gravado (os registros de antes): o mesmo, sem o tempo.
            first = swap ? UnsureBlockText.swapLead : UnsureBlockText.sendLead
        }
        let consequence: String
        switch (action, swap) {
        case (.swap, true): consequence = kitText("Se você trocar de novo agora, as duas podem ser executadas.")
        case (.swap, false): consequence = kitText("Se você trocar agora, o envio e a troca podem ser executados.")
        case (.send, _): consequence = kitText("Se você enviar agora, a troca e o envio podem ser executados.")
        }
        return first + " " + consequence
    }
}

extension EVMNetworkState {
    /// O estado lido da rede com a fila local do app e, numa troca em varias pernas, as
    /// transacoes das pernas anteriores deste mesmo plano (`plannedAhead`, que ainda nem
    /// foram transmitidas e que `plannedNext` segue).
    func applying(_ queue: PendingNonceQueue?, plannedNext: UInt64? = nil, plannedAhead: UInt64 = 0) -> EVMNetworkState {
        let next = plannedNext ?? queue?.nextNonce
        let pending = UInt64(queue?.pendingHashes.count ?? 0) + plannedAhead
        return withLocalQueue(nextNonce: next, pendingCount: pending)
    }
}

/// O pedido que o dono mandou revisar, guardado antes de a tela esperar sozinha a transacao anterior confirmar (ate um
/// minuto, `queueFreed` no iOS e `filaSoltou` no Android). Quando a fila solta, a revisao so segue se a tela ainda mostra
/// o mesmo pedido: o dono que mexeu no destino, no ativo, na rede ou no valor durante a espera nao e levado sozinho a
/// revisao de um pedido que ele nao mandou revisar (revisao de 08/12/2026, B12).
public struct SendReviewRequest: Sendable, Equatable {
    public let destination: String?
    public let assetID: String?
    public let chainID: String?
    /// O valor como esta escrito na tela, e nao o numero lido dele.
    public let amountText: String
    public let sendAll: Bool

    public init(destination: String?, assetID: String?, chainID: String?, amountText: String, sendAll: Bool) {
        self.destination = destination
        self.assetID = assetID
        self.chainID = chainID
        self.amountText = amountText
        self.sendAll = sendAll
    }
}

/// De quanto em quanto a tela confere a fila com o aviso da transacao anterior na tela (`watchQueue` no iOS, o efeito de
/// `envio.conferirFila` no Android): 10 s nos dois primeiros minutos, 30 s depois. A tela esquecida aberta nao fica
/// perguntando a rede a cada 10 s (B9). O Android repete os mesmos numeros no Kotlin.
public enum QueueWatchPace {
    public static let fastSeconds = 10
    public static let slowSeconds = 30
    public static let fastFor: TimeInterval = 120

    public static func seconds(elapsed: TimeInterval) -> Int { elapsed < fastFor ? fastSeconds : slowSeconds }
}

/// O texto da transmissao em que um provedor recusou e outro ficou em silencio (`BroadcastUnanswered`): o motivo da recusa
/// aparece, e a frase nunca diz que nada saiu, porque o provedor em silencio pode ter recebido os bytes.
public enum BroadcastUnansweredText {
    public static func text(_ reason: BroadcastRejection) -> String {
        switch reason {
        case .insufficientFunds:
            return kitText("Um provedor recusou por saldo insuficiente. Outro não respondeu. Confira a Atividade antes de enviar de novo.")
        case .expired:
            return kitText("Um provedor recusou porque o prazo venceu. Outro não respondeu. Confira a Atividade antes de enviar de novo.")
        case .invalidSignature:
            return kitText("Um provedor recusou a assinatura. Outro não respondeu. Confira a Atividade antes de enviar de novo.")
        default:
            return kitText("Um provedor recusou o envio. Outro não respondeu. Confira a Atividade antes de enviar de novo.")
        }
    }
}

public enum FeeLevel: String, Sendable, CaseIterable { case slow, normal, fast }

public struct DestinationInfo: Sendable {
    public var exists: Bool
    /// A propria rede exige tag/memo (RequireDest, SEP-29).
    public var requiresTag: Bool
    public var isContract: Bool
    /// Minimo para ativar a conta de destino, quando ela ainda nao existe.
    public var activationMinimum: BigUInt?
    public var note: String?

    public init(exists: Bool = true, requiresTag: Bool = false, isContract: Bool = false, activationMinimum: BigUInt? = nil, note: String? = nil) {
        self.exists = exists
        self.requiresTag = requiresTag
        self.isContract = isContract
        self.activationMinimum = activationMinimum
        self.note = note
    }
}

public struct Spendable: Sendable {
    /// Quanto pode sair agora. Com `feeShortfall`, e o saldo que a conta TEM (nada sai ate a moeda da taxa chegar):
    /// a tela mostra o saldo de verdade em vez de zero, e quem le `amount` como limite tem de olhar `feeShortfall` antes.
    public let amount: BigUInt
    /// "1 XRP fica reservado pela rede enquanto a conta existir."
    public let reserveNote: String?
    public let feeNote: String?
    /// Falta a moeda que paga a taxa da rede: nenhum valor sai agora, e o plano recusaria. nil quando da para enviar.
    public let feeShortfall: FeeShortfall?

    public init(amount: BigUInt, reserveNote: String? = nil, feeNote: String? = nil, feeShortfall: FeeShortfall? = nil) {
        self.amount = amount
        self.reserveNote = reserveNote
        self.feeNote = feeNote
        self.feeShortfall = feeShortfall
    }

    /// A propria moeda da rede. `free` e o que a conta tem fora da reserva, `maximum` o que sai depois da taxa. Com saldo
    /// livre e nada para sair, a taxa nao cabe: devolve o saldo livre com `feeShortfall`, em vez de zero sem explicacao
    /// (pedido do dono, 07/12/2026). Sem saldo livre, zero, como sempre: ai a nota da reserva explica.
    public static func native(
        maximum: BigUInt, free: BigUInt, fee: BigUInt?, chain: Chain, reserveNote: String? = nil, feeNote: String? = nil
    ) -> Spendable {
        guard maximum.isZero, !free.isZero else { return Spendable(amount: maximum, reserveNote: reserveNote, feeNote: feeNote) }
        let missing = fee.flatMap { $0 > free ? $0 - free : nil }
        return Spendable(amount: free, reserveNote: reserveNote, feeShortfall: FeeShortfall(chain: chain, missing: missing, sendsFeeCoin: true))
    }

    /// Token: o saldo do token, com a falta da moeda da taxa. `needed` e `available` na moeda da rede, quando o motor sabe.
    public static func tokenWithoutFee(
        balance: BigUInt, chain: Chain, needed: BigUInt? = nil, available: BigUInt? = nil, tokenAccountFor symbol: String? = nil,
        reserveNote: String? = nil
    ) -> Spendable {
        var missing: BigUInt?
        if let needed, let available, needed > available { missing = needed - available }
        return Spendable(
            amount: balance, reserveNote: reserveNote,
            feeShortfall: FeeShortfall(chain: chain, missing: missing, sendsFeeCoin: false, tokenAccountFor: symbol)
        )
    }
}

/// Falta a moeda que paga a taxa da rede (`Spendable.feeShortfall`). Os textos saem daqui, iguais no iPhone e no Android.
public struct FeeShortfall: Sendable, Equatable {
    public let chain: Chain
    /// Quanto falta da moeda da rede, nas unidades minimas dela. nil quando o motor nao sabe dizer.
    public let missing: BigUInt?
    /// O envio e da propria moeda da rede (o saldo dela nao cobre a taxa), e nao de um token.
    public let sendsFeeCoin: Bool
    /// Solana: alem da taxa, falta o deposito da conta deste token que o destino ainda nao tem. O simbolo do token.
    public let tokenAccountFor: String?

    public init(chain: Chain, missing: BigUInt? = nil, sendsFeeCoin: Bool = false, tokenAccountFor: String? = nil) {
        self.chain = chain
        self.missing = missing
        self.sendsFeeCoin = sendsFeeCoin
        self.tokenAccountFor = tokenAccountFor
    }

    /// A moeda que paga a taxa: "ETH".
    public var symbol: String { chain.nativeSymbol }

    /// O titulo do aviso e o rotulo do botao desligado.
    public var title: String { kitText("Falta \(symbol) para a taxa") }

    /// O botao que abre o Receber ja na moeda da taxa.
    public var receiveTitle: String { kitText("Receber \(symbol)") }

    public var message: String {
        let base: String
        if sendsFeeCoin {
            base = kitText("O saldo de \(symbol) não cobre a taxa da rede agora.")
        } else if let token = tokenAccountFor {
            base = kitText("A taxa da rede \(chain.name) e a criação da conta de \(token) do destino são pagas em \(symbol). Receba \(symbol) nesta carteira para enviar.")
        } else {
            base = kitText("A taxa da rede \(chain.name) é paga em \(symbol). Receba \(symbol) nesta carteira para enviar.")
        }
        guard let missing, !missing.isZero else { return base }
        let amount = EngineFormat.amount(Self.roundedUp(missing), decimals: chain.nativeDecimals, symbol: symbol)
        return base + " " + kitText("Faltam cerca de \(amount).")
    }

    /// Para cima, com 2 algarismos que contam: "cerca de 0,00042 ETH", e nunca menos do que falta.
    static func roundedUp(_ value: BigUInt) -> BigUInt {
        let digits = value.decimalString.count
        guard digits > 2 else { return value }
        let factor = BigUInt.power(of: 10, digits - 2)
        let floor = value / factor * factor
        return floor == value ? value : floor + factor
    }
}

/// De que destino e a tag, o memo ou o comentario que esta no campo (pentest de 07/12/2026). A tag de um contato ou de um QR
/// ficava quando o endereco era trocado a mao, e numa corretora o deposito cairia na conta de outro cliente. A tag pertence ao
/// destino validado em que ela entrou: quando o destino validado e OUTRO, ela sai. A mesma regra no iPhone e no Android.
public struct TagOwner: Sendable, Equatable {
    private var key: String?

    public init() {}

    /// O contato escolhido ou o codigo lido traz a tag junto do endereco: ela e deste texto, antes mesmo de ele validar.
    public mutating func claim(_ text: String, chain: Chain) {
        key = Self.key(chain, text.trimmingCharacters(in: .whitespacesAndNewlines), nil)
    }

    /// O destino acabou de validar. Devolve true quando a tag do campo era de outro destino e tem de sair (com a que veio do
    /// link). `embedded` e a tag que o proprio endereco traz (X-address): outro X-address da mesma conta e outro destino.
    public mutating func settle(validated address: String, embedded: String?, typed text: String, chain: Chain) -> Bool {
        let now = Self.key(chain, address, embedded)
        defer { key = now }
        guard let key else { return false }
        return key != now && key != Self.key(chain, text.trimmingCharacters(in: .whitespacesAndNewlines), nil)
    }

    /// O que a tela diz quando a tag do destino de antes saiu do campo, com o nome que o campo tem nesta rede.
    public static func clearedNote(_ kind: Chain.DestinationTagKind) -> String {
        switch kind {
        case .stellarMemo: return kitText("O memo era do endereço anterior e foi apagado.")
        case .tonComment: return kitText("O comentário era do endereço anterior e foi apagado.")
        default: return kitText("A tag era do endereço anterior e foi apagada.")
        }
    }

    /// O campo do destino foi esvaziado de proposito ("Editar"): a tag ja saiu com ele.
    public mutating func reset() { key = nil }

    private static func key(_ chain: Chain, _ address: String, _ embedded: String?) -> String {
        "\(chain.id)|\(address)|\(embedded ?? "")"
    }
}

/// Por que uma carteira deste aparelho nao pode ser escolhida em "Minhas carteiras" no destino do envio (pedido do dono,
/// 07/12/2026: elas sumiam da lista sem explicacao). As regras sao as de sempre, e nenhuma afrouxa: a carteira barrada so
/// passa a aparecer, apagada, com o motivo. O iPhone e o Android perguntam aqui, e so entra na lista quem recebe nil.
public enum OwnWalletBlock: String, Sendable, CaseIterable {
    /// So observa: nao e chave do dono.
    case watchOnly
    case noAccount
    /// Sem copia conferida das palavras: nao recebe por caminho nenhum.
    case noBackup
    /// Outra chave ou contrato no controle da conta nesta rede (ou a Tron da carteira em outra chave).
    case foreignControl
    /// Importada, e o controle nesta rede ainda nao foi conferido (a rede nao respondeu).
    case controlUnchecked

    public static func first(signs: Bool, hasAccount: Bool, hasBackup: Bool, foreignControl: Bool, controlChecked: Bool) -> OwnWalletBlock? {
        if !signs { return .watchOnly }
        if !hasAccount { return .noAccount }
        if !hasBackup { return .noBackup }
        if foreignControl { return .foreignControl }
        if !controlChecked { return .controlUnchecked }
        return nil
    }

    public var reason: String {
        switch self {
        case .watchOnly: return kitText("Carteira só de observação")
        case .noAccount: return kitText("Sem conta nesta rede")
        case .noBackup: return kitText("Confira as palavras desta carteira para receber nela")
        case .foreignControl: return kitText("Outra chave controla esta conta")
        case .controlUnchecked: return kitText("Ainda não conferida nesta rede. Abra a carteira com internet e tente de novo.")
        }
    }
}

public enum TransferStatus: Sendable, Equatable {
    case pending
    case confirmed(detail: String?)
    case failed(reason: String)
}

/// O erro que a tela mostra. `message` ja vem em portugues, sem travessao e sem
/// dado que o provedor devolveu.
public enum SendEngineError: LocalizedError, Equatable {
    case unsupported(Chain)
    case message(String)
    /// O recurso nao existe nesta versao para esta rede (sem indexador publico, sem
    /// protocolo avaliado). Tentar de novo nao muda nada: a tela diz o motivo e nao
    /// oferece "tentar de novo".
    case unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .unsupported(let chain): return "Enviar pela rede \(chain.name) chega numa atualização em breve. Receber já funciona."
        case .message(let text), .unavailable(let text): return text
        }
    }
}

/// Enderecos UTXO ja usados, por rede: indices de recebimento e troco.
public struct UTXOUsage: Codable, Equatable, Hashable, Sendable {
    public var receiveUsed: Int
    public var changeUsed: Int

    public init(receiveUsed: Int = 0, changeUsed: Int = 0) {
        self.receiveUsed = receiveUsed
        self.changeUsed = changeUsed
    }

    /// Os indices de recebimento que o aviso de recebimento confere: os dois ultimos usados e o
    /// proximo. Troco e moeda do proprio dono, nao recebimento; e conferir todos os usados juntos,
    /// do mesmo IP, de tempos em tempos, entregava ao provedor a ligacao entre eles (auditoria de
    /// privacidade, 22/10/2026).
    public var receiptIndices: ClosedRange<Int> { max(0, receiveUsed - 2)...max(0, receiveUsed) }
}

/// Os motores disponiveis nesta versao. Cada familia registra os seus no proprio
/// arquivo (Families/), para os motores de redes diferentes nunca disputarem linha.
public enum SendEngines {
    public static func engine(for chain: Chain) -> (any SendEngine)? {
        switch chain.family {
        case .utxo: return EngineRegistry.utxoSend(chain)
        case .evm: return EngineRegistry.evmSend(chain)
        case .solana: return EngineRegistry.solanaSend(chain)
        case .xrpl: return EngineRegistry.xrplSend(chain)
        case .stellar: return EngineRegistry.stellarSend(chain)
        case .tron: return EngineRegistry.tronSend(chain)
        case .ton: return EngineRegistry.tonSend(chain)
        case .sui: return EngineRegistry.suiSend(chain)
        case .cardano: return EngineRegistry.cardanoSend(chain)
        case .polkadot: return EngineRegistry.polkadotSend(chain)
        case .near: return EngineRegistry.nearSend(chain)
        case .aptos: return EngineRegistry.aptosSend(chain)
        }
    }
}

extension SendEngine {
    /// Depois de um envio, o novo uso de enderecos UTXO (indice de troco que
    /// avancou). Nil quando a rede nao tem isso ou nada mudou.
    public func usage(after plan: SigningPlan, current: UTXOUsage?) -> UTXOUsage? { nil }

    public func sighting(_ id: String, chain: Chain, from: String, nonce: UInt64) async -> EVMReader.Sighting? { nil }

    public func minedNonce(chain: Chain, from: String, above: UInt64?) async -> UInt64? { nil }
    public func inclusionProven(chain: Chain, from: String) async -> Bool { false }

    /// Sem leitura propria (a EVM, que nao usa o registro): o `status`, e pendente conta como "sem resposta", que nunca
    /// tira nada do registro.
    public func lookup(_ send: UnsureSend, chain: Chain) async -> SendLookup {
        switch await status(send.hash, chain: chain) {
        case .confirmed: return .confirmed
        case .failed(let reason): return .failed(reason: reason)
        case .pending: return .noAnswer
        }
    }

    public func unsureContext(for plan: SigningPlan) -> String? { nil }

    public func unsureContext(for plan: SigningPlan, window: SigningWindow) -> String? { unsureContext(for: plan) }

    public func expiry(of signed: [SignedTransaction], plan: SigningPlan, chain: Chain) async -> SignedExpiry { .unknown }

    public func unsureBound(for plan: SigningPlan, signed: [SignedTransaction], window: SigningWindow) async -> UnsureBound? { nil }
}
