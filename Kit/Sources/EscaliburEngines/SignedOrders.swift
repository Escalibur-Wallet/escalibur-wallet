import EscaliburChains
import EscaliburCore
import Foundation

/// Uma ordem limite da CoW assinada neste aparelho que a CoW disse ter recusado, ou cuja criacao
/// ficou sem resposta certa (segunda passada da auditoria de 03/11/2026). A assinatura vale ate o
/// `validTo` do UID, e uma API maliciosa pode guardar a ordem e responder "recusei": o app guarda o
/// que ela e (nada de segredo: o UID, os ativos, os valores e o vencimento), mostra em Ordens abertas
/// como ordem viva, conta no que esta preso e oferece o cancelamento na cadeia. Sai quando vence ou
/// quando a cadeia, e nao a API, diz que ela terminou.
public struct SignedOrderRecord: Codable, Equatable, Sendable {
    public let walletID: UUID
    /// O UID da CoW, hex com `0x`.
    public let id: String
    public let chainID: String
    public let sellAssetID: String
    public let buyAssetID: String
    /// O que a ordem vende inteira e o minimo que recebe por isso.
    public let sellAmount: BigUInt
    public let minimumBuy: BigUInt
    public let expiresAt: Date
    public let createdAt: Date
    /// O que a cadeia ja liquidou na ultima leitura do `filledAmount` (zero ate ler).
    public var filled: BigUInt

    /// nil fora da CoW ou com um UID que nao e da CoW: so ela tem o registro na cadeia que diz quando
    /// a ordem terminou.
    public init?(_ order: OpenOrder, walletID: UUID, now: Date = Date()) {
        guard CoWProtocol.supports(order.chain), order.id.hasPrefix("0x"), let uid = Hex.decode(order.id),
              uid.count == CoWProtocol.uidLength, let validTo = CoWProtocol.validTo(ofUID: uid) else { return nil }
        self.walletID = walletID
        id = order.id.lowercased()
        chainID = order.chain.id
        sellAssetID = order.sellAssetID
        buyAssetID = order.buyAssetID
        sellAmount = order.totalSell ?? order.remainingSell
        minimumBuy = order.minimumBuy
        expiresAt = Date(timeIntervalSince1970: TimeInterval(validTo))
        createdAt = order.createdAt ?? now
        filled = 0
    }

    /// Terminou na cadeia: liquidada por inteiro, ou cancelada (o `invalidateOrder` leva o
    /// `filledAmount` ao maximo).
    public var finished: Bool { filled >= sellAmount }

    /// Como a lista mostra: `sources` 0 (nenhuma fonte listou, so este aparelho sabe dela) e so o
    /// cancelamento na cadeia, o unico que nao depende da CoW.
    public var order: OpenOrder? {
        guard let chain = Chain.all.first(where: { $0.id == chainID }), !sellAmount.isZero else { return nil }
        let remaining = sellAmount.subtractingReportingUnderflow(filled) ?? 0
        // O minimo pelo que falta vender, no preco gravado: para cima, nunca abaixo dele.
        let minimum = filled.isZero ? minimumBuy : (minimumBuy * remaining + sellAmount - 1) / sellAmount
        return OpenOrder(
            id: id, chain: chain, sellAssetID: sellAssetID, buyAssetID: buyAssetID, remainingSell: remaining, minimumBuy: minimum,
            expiresAt: expiresAt, sources: 0, cancellations: [.onchain], totalSell: sellAmount, createdAt: createdAt
        )
    }
}

/// O que a cadeia diz de uma ordem guardada: quanto o contrato ja liquidou (o maximo depois do
/// `invalidateOrder`, o menor de duas fontes) e o tempo do ultimo bloco (o menor de duas fontes).
public struct SignedOrderChainState: Sendable, Equatable {
    public let filled: BigUInt
    public let chainTime: Date

    public init(filled: BigUInt, chainTime: Date) {
        self.filled = filled
        self.chainTime = chainTime
    }
}

extension SignedOrderRecord {
    /// A CoW lista esta mesma ordem, com os mesmos ativos, o mesmo valor e o mesmo vencimento. Com outro
    /// valor no mesmo UID ela mente, e a guardada fica no lugar (terceira passada da auditoria de 03/11/2026).
    func matches(_ listed: OpenOrder) -> Bool {
        listed.id.lowercased() == id && listed.chain.id == chainID
            && listed.sellAssetID.lowercased() == sellAssetID.lowercased() && listed.buyAssetID.lowercased() == buyAssetID.lowercased()
            && (listed.totalSell ?? listed.remainingSell) == sellAmount
            && listed.expiresAt.map { Int($0.timeIntervalSince1970) } == Int(expiresAt.timeIntervalSince1970)
    }
}

/// As ordens assinadas guardadas (`SignedOrderRecord`), as mesmas regras no iOS e no Android.
public enum SignedOrders {
    /// O contrato aceita a ordem enquanto `validTo >= block.timestamp`, e redes com varios blocos no mesmo
    /// segundo (Arbitrum, BNB) ainda executam no segundo do vencimento: a guardada so sai um minuto depois
    /// (quarta passada da auditoria de 03/11/2026).
    public static let expiryMargin: TimeInterval = 60

    /// Guarda uma ordem: a mesma ordem guardada de novo nao duplica.
    public static func adding(_ record: SignedOrderRecord, to records: [SignedOrderRecord]?) -> [SignedOrderRecord] {
        (records ?? []).filter { $0.id != record.id } + [record]
    }

    /// Le na cadeia o que cada guardada desta carteira ja liquidou e devolve as que continuam: sai a
    /// vencida pelo tempo do bloco (o contrato compara o `validTo` com ele, e nao com o relogio do
    /// aparelho) e a que a cadeia da por terminada. A que a cadeia nao respondeu fica como estava: uma
    /// ordem que ainda pode executar nunca some por falta de resposta. As de outras carteiras e as das
    /// redes em `skippingChains` (desligadas em Ajustes) voltam intactas, sem consulta: ler o UID de uma
    /// carteira com a tela de outra ligaria as duas nos provedores, e o UID traz o dono (terceira passada
    /// da auditoria de 03/11/2026).
    /// `existingWallets`: as carteiras que ainda existem; a guardada de outra sai, sem consulta (o UID traz o
    /// endereco da carteira apagada, quarta passada da auditoria de 03/11/2026).
    public static func refreshed(_ records: [SignedOrderRecord], wallet: UUID, existingWallets: Set<UUID>? = nil,
                                 skippingChains: Set<String> = [],
                                 state: (SignedOrderRecord) async -> SignedOrderChainState?) async -> [SignedOrderRecord] {
        var kept: [SignedOrderRecord] = []
        for var record in records {
            if let existingWallets, !existingWallets.contains(record.walletID) { continue }
            guard record.walletID == wallet, !skippingChains.contains(record.chainID), let read = await state(record) else {
                kept.append(record)
                continue
            }
            guard read.chainTime <= record.expiresAt.addingTimeInterval(expiryMargin) else { continue }
            if read.filled > record.filled { record.filled = read.filled }
            if !record.finished { kept.append(record) }
        }
        return kept
    }

    /// A lista da CoW com as guardadas desta carteira: a que a CoW nao lista entra como aberta; a que ela
    /// lista igual aparece uma vez, a da CoW; a que ela lista com outros valores no mesmo UID e trocada pela
    /// guardada. A guardada continua ate a cadeia dizer que terminou, mesmo quando a CoW a lista.
    public static func merged(_ listed: [OpenOrder], records: [SignedOrderRecord]?, wallet: UUID) -> [OpenOrder] {
        var out = listed
        for record in records ?? [] where record.walletID == wallet && !record.finished {
            guard let order = record.order else { continue }
            if let index = out.firstIndex(where: { $0.id.lowercased() == record.id }) {
                if !record.matches(out[index]) { out[index] = order }
            } else {
                out.append(order)
            }
        }
        return out
    }

    /// Marca, na lista ja juntada, as guardadas que o livro recusou (`OpenOrder.refusedByBook`), perguntando ao
    /// motor da rede de cada uma. A resposta, "recusada" ou nao, vale 5 minutos por ordem e e perguntada de novo.
    ///
    /// Por que isto existe (pergunta do dono em 08/12/2026: "Livre 102 USDC, o resto em ordens", com ordens de compra de
    /// um token que a CoW nao negocia): a guardada conta no que esta preso porque uma API maliciosa poderia guardar a
    /// ordem e responder "recusei". Quando o motivo e do token (a CoW nao o negocia, conferido agora por uma cotacao
    /// publica) e o livro nao tem a ordem em duas consultas espacadas, ela nao executa la, e segurar o saldo do dono por
    /// ate um ano nao protege nada. O risco que sobra: a assinatura vale ate o prazo; se a CoW passasse a aceitar o
    /// token, quem tem a ordem assinada (so a CoW e este aparelho) poderia registra-la, e ela executaria pelo preco que
    /// o dono assinou, se o saldo e a autorizacao ainda estivessem la. Por isso ela continua na lista, com o cancelamento
    /// na cadeia, que invalida a assinatura de vez. A incerta (sem resposta do livro) continua contando.
    public static func markingRefused(_ orders: [OpenOrder]) async -> [OpenOrder] {
        var out = orders
        for index in out.indices where out[index].sources == 0 {
            let id = out[index].id.lowercased()
            switch refusedMemory.known(id) {
            case true?: out[index].refusedByBook = true
            case false?: break
            case nil:
                guard let engine = TradeEngines.engine(for: out[index].chain) else { continue }
                let refused = await engine.bookRefusesForGood(out[index])
                refusedMemory.note(id, refused)
                out[index].refusedByBook = refused
            }
        }
        return out
    }

    /// O que as ordens abertas ainda vao vender de um ativo, para o "livre" da troca, da ponte e do envio: a recusada de
    /// vez pelo livro nao conta.
    /// As gemeas de uma ordem nas duas (CoW e 1inch, ligadas pelo `siblingID` uma da outra) vendem o mesmo saldo: contam uma
    /// vez, pela maior do que falta vender. Antes uma ordem de 1.000 unidades nas duas prendia 2.000 (14/12/2026). So o
    /// "livre": a autorizacao de cada livro (`openTotal`) continua somando as duas.
    ///
    /// A gemea ja executada (`executedTwin`) so sai da conta quando nao tem mais nada a vender (`remainingSell` zero) ou e a
    /// linha montada pelo app so para mostrar a execucao, que nenhum livro lista (sem cancelamento possivel). Pentest de
    /// 15/12/2026, D2: antes toda `executedTwin` saia, e a da CoW executada so em parte, ainda aberta no livro e podendo
    /// vender o resto, aparecia como saldo livre na troca, na ponte e no envio.
    public static func locked(_ orders: [OpenOrder], assetID: String, chainID: String) -> BigUInt {
        let id = assetID.lowercased()
        let counted = orders.filter {
            $0.sellAssetID.lowercased() == id && $0.chain.id == chainID && !$0.refusedByBook && !finishedTwin($0)
        }
        var paired = Set<Int>()
        var total = BigUInt()
        for (index, order) in counted.enumerated() where !paired.contains(index) {
            let own = order.id.lowercased()
            let twin = order.siblingID.flatMap { sibling in
                counted.indices.first { other in
                    other != index && !paired.contains(other) && counted[other].id.lowercased() == sibling.lowercased()
                        && counted[other].siblingID?.lowercased() == own
                }
            }
            guard let twin else { total = total + order.remainingSell; continue }
            paired.formUnion([index, twin])
            total = total + max(order.remainingSell, counted[twin].remainingSell)
        }
        return total
    }

    /// A gemea executada que nao prende mais nada: sem resto a vender, ou a linha sintetica da execucao (montada pelo app em
    /// `EVMOneInchOrders` com `cancellations` vazio: nenhum livro a lista, nada a cancelar). A que o livro ainda lista (com
    /// cancelamento) e tem resto conta (pentest de 15/12/2026, D2).
    public static func finishedTwin(_ order: OpenOrder) -> Bool {
        guard order.twin == .executedTwin else { return false }
        return order.remainingSell.isZero || order.cancellations.isEmpty
    }

    /// A etiqueta da linha de uma guardada: recusada de vez, ou sem confirmacao.
    public static func keptLabel(_ order: OpenOrder) -> String {
        order.refusedByBook ? kitText("Recusada pela CoW") : kitText("Sem confirmação da CoW")
    }

    /// O que o dono deve fazer com uma guardada, numa frase, no detalhe da ordem (o mesmo no iOS e no Android).
    public static func keptNote(_ order: OpenOrder) -> String {
        guard order.refusedByBook else {
            return kitText("A CoW disse que recusou esta ordem, ou não respondeu com certeza. A ordem assinada vale até vencer, e só o cancelamento na cadeia garante que ela não executa.")
        }
        // Sem garantia de que ela nao executa (M4, 08/12/2026): quem disse que recusou foi so a CoW, e a assinatura vale
        // ate o prazo. O texto diz o que se sabe, o que ainda pode acontecer e a saida. Auditoria 3 de 17/12/2026: os apps nao
        // tem mais tela que reduz ou retira a autorizacao (decisao do dono); a saida e o cancelamento na cadeia.
        guard let expiry = order.expiresAt else { return refusedNote }
        return kitText("A CoW respondeu que não aceitou esta ordem. A assinatura vale até \(NumberStyle.current.utcStamp(expiry)), e a ordem pode executar pelo preço assinado se a CoW voltar a aceitar. Cancelar na cadeia impede isso. A autorização fica no valor exato e é refeita na próxima ordem deste token.")
    }

    /// O mesmo, na tela da recusa, logo depois de a CoW recusar (a data esta na lista de ordens).
    public static let refusedNote = kitText("A CoW respondeu que não aceitou esta ordem. A assinatura vale até o prazo da ordem, e ela pode executar pelo preço assinado se a CoW voltar a aceitar. Cancelar na cadeia impede isso. A autorização fica no valor exato e é refeita na próxima ordem deste token.")

    /// A autorizacao que a ordem guardada usa, para o "Retirar autorização" ao lado do cancelar na cadeia (M4): o token
    /// vendido (a embrulhada, quando a ordem vende a moeda nativa) ao VaultRelayer da CoW. O valor e so o da tela ate a
    /// revisao: o plano da retirada le a autorizacao de agora em duas fontes. `nil` fora da CoW ou sem o token.
    /// `sell`: o ativo vendido como a tela o conhece (da lista, ou a moeda adicionada pelo dono).
    public static func allowance(of order: OpenOrder, sell: Asset?) -> TradeAllowance? {
        guard order.venue == .cow, CoWProtocol.supports(order.chain) else { return nil }
        var asset = sell
        if order.sellAssetID == Asset.native(order.chain).id {
            asset = CoWProtocol.wrappedNative(on: order.chain).map { wrapped in
                TokenRegistry.find(chainID: order.chain.id, contract: wrapped.contract.checksummed)
                    ?? Asset(chainID: order.chain.id, kind: .token(contract: wrapped.contract.checksummed), symbol: wrapped.symbol, name: wrapped.symbol,
                             decimals: Int(wrapped.decimals), coingeckoID: nil, isStablecoin: false)
            }
        }
        guard let asset, asset.chainID == order.chain.id, case .token = asset.kind else { return nil }
        return TradeAllowance(asset: asset, spender: CoWProtocol.vaultRelayer, spenderName: "CoW Swap", amount: order.totalSell ?? order.remainingSell)
    }

    /// As autorizacoes que uma ordem aberta usa: retirar uma delas impede a ordem de executar, sem aviso do livro (M3,
    /// 08/12/2026). A da CoW usa a do token vendido ao VaultRelayer; a da 1inch, ao router da 1inch. A revisao da retirada
    /// avisa.
    public static func usedByOpenOrder(_ allowance: TradeAllowance, orders: [OpenOrder]) -> Bool {
        guard case .token(let contract) = allowance.asset.kind, let token = try? EVMAddress(contract),
              let chain = Chain.all.first(where: { $0.id == allowance.asset.chainID }) else { return false }
        return orders.contains { order in
            guard order.chain.id == chain.id, !order.remainingSell.isZero else { return false }
            let spenders: [EVMAddress]
            switch order.venue {
            case .cow: spenders = [CoWProtocol.vaultRelayer]
            case .oneInch: spenders = [OneInchProtocol.router]
            case .both: spenders = [CoWProtocol.vaultRelayer, OneInchProtocol.router]
            }
            guard spenders.contains(allowance.spender) else { return false }
            return EVMTradeEngine.token(ofAssetID: order.sellAssetID, chain: chain, buying: false) == token
        }
    }

    /// B1 (revisao final de 08/12/2026): quanto as ordens abertas ainda precisam desta autorizacao, pela mesma regra de
    /// `usedByOpenOrder` (a ordem nas duas usa os dois spenders; a que vende a moeda nativa usa a da embrulhada). E o piso do
    /// "Reduzir" nos dois apps.
    public static func openTotal(_ allowance: TradeAllowance, orders: [OpenOrder]) -> BigUInt {
        guard case .token(let contract) = allowance.asset.kind, let token = try? EVMAddress(contract),
              let chain = Chain.all.first(where: { $0.id == allowance.asset.chainID }) else { return 0 }
        return orders.reduce(BigUInt()) { sum, order in
            guard order.chain.id == chain.id, !order.remainingSell.isZero else { return sum }
            let spenders: [EVMAddress]
            switch order.venue {
            case .cow: spenders = [CoWProtocol.vaultRelayer]
            case .oneInch: spenders = [OneInchProtocol.router]
            case .both: spenders = [CoWProtocol.vaultRelayer, OneInchProtocol.router]
            }
            guard spenders.contains(allowance.spender), EVMTradeEngine.token(ofAssetID: order.sellAssetID, chain: chain, buying: false) == token
            else { return sum }
            return sum + order.remainingSell
        }
    }

    /// O aviso da revisao da retirada, quando ha ordem aberta que usa a autorizacao (o mesmo nos dois apps).
    public static let allowanceInUseNote = kitText("Há ordem aberta que usa esta autorização. Retirar impede a ordem de executar.")

    /// O spender de um livro de ordem limite (VaultRelayer da CoW, router da 1inch): a autorizacao a ele pode estar sendo usada
    /// por uma ordem aberta.
    public static func isBookSpender(_ spender: EVMAddress) -> Bool {
        spender == CoWProtocol.vaultRelayer || spender == OneInchProtocol.router
    }

    static let refusedMemory = RefusedMemory()

    final class RefusedMemory: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [String: (refused: Bool, at: Date)] = [:]
        static let lifetime: TimeInterval = 300

        func known(_ id: String, now: Date = Date()) -> Bool? {
            lock.withLock {
                // O "recusada" vence como o "nao": se a CoW passar a negociar o token ou a ordem aparecer no livro, a ordem
                // volta a contar no que esta preso na consulta seguinte (M4, 08/12/2026). Antes o "recusada" ficava ate o
                // app fechar.
                guard let answer = answers[id], now.timeIntervalSince(answer.at) < Self.lifetime else { return nil }
                return answer.refused
            }
        }

        func note(_ id: String, _ refused: Bool, now: Date = Date()) {
            lock.withLock { answers[id] = (refused, now) }
        }

        func forgetAll() { lock.withLock { answers = [:] } }
    }

    /// O que a cadeia diz de uma guardada, lido pelo motor da rede dela. nil sem resposta.
    public static func onChainState(_ record: SignedOrderRecord) async -> SignedOrderChainState? {
        guard let order = record.order, let engine = TradeEngines.engine(for: order.chain) else { return nil }
        return try? await engine.onChainState(order)
    }
}
