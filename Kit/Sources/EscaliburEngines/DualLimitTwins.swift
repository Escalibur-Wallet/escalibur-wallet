import EscaliburChains
import EscaliburCore
import Foundation

/// A lista de ordens abertas e os registros das gemeas depois da leitura (o app grava os registros que voltam).
public struct OpenOrdersRead: Sendable {
    public let orders: [OpenOrder]
    public let twins: [DualLimitTwin]
    /// Os hashes dos registros da 1inch (`OneInchOrderRecord`) que acabaram: a faixa fechada na rede (as duas fontes) ou o
    /// prazo passado. O app os tira; os outros ficam.
    public let oneInchClosed: Set<String>
    /// A lista da 1inch nao respondeu nesta leitura (ou esta na espera depois de uma falha): as ordens assinadas fora deste
    /// aparelho podem faltar, e a lista diz isso (`DualLimitTexts.oneInchListFailed`).
    public let oneInchListFailed: Bool
    /// Pentest de 15/12/2026, B1: os registros da 1inch e as gemeas que esta leitura viu como nunca enviados (nao listados,
    /// sem vigia; as gemeas voltam em `twins` como vieram). So informam: o app tira o nao enviado pelo guardado na hora de
    /// gravar (`OneInchOrderRecords.afterRead`, `DualLimitTwin.afterRead`), nunca por estas listas.
    public let oneInchNeverSent: Set<String>
    public let neverSentTwins: Set<String>

    public init(orders: [OpenOrder], twins: [DualLimitTwin], oneInchClosed: Set<String> = [], oneInchListFailed: Bool = false,
                oneInchNeverSent: Set<String> = [], neverSentTwins: Set<String> = []) {
        self.orders = orders
        self.twins = twins
        self.oneInchClosed = oneInchClosed
        self.oneInchListFailed = oneInchListFailed
        self.oneInchNeverSent = oneInchNeverSent
        self.neverSentTwins = neverSentTwins
    }
}

/// Os textos da lista, iguais no iOS e no Android.
public enum DualLimitTexts {
    public static let unfunded = kitText("Sem saldo para executar agora. Volta a valer se o saldo voltar, até vencer.")
    public static let cancelOneInch = kitText("Cancelar a ordem da 1inch")
    /// A nota da ordem que sobrou do par depois que a outra executou (decisao do dono, 07/12/2026): o app nao cancela nada
    /// sozinho, e o cancelar dela e a acao principal.
    public static let otherFilledStillValid = kitText("A outra ordem do par executou; esta ainda vale")
    /// O registro da ordem da 1inch nao foi gravado antes do envio (a gravacao recusada): a tela de concluida diz isso.
    public static let recordNotSaved = kitText("A ordem saiu, mas este aparelho não conseguiu gravar o registro dela. Se a 1inch não responder, ela pode faltar em Ordens abertas e no cancelamento por lá.")
    /// A lista da 1inch falhou: as linhas da 1inch sao as dos registros deste aparelho e das gemeas.
    public static let oneInchListFailed = kitText("A 1inch não respondeu: ordens da 1inch assinadas fora deste aparelho podem faltar nesta lista.")

    /// A nota de uma ordem que tem gemea, pelo livro dela e pelo estado das duas.
    public static func note(_ order: OpenOrder) -> String? {
        guard let twin = order.twin else { return nil }
        let other = order.venue == .oneInch ? "CoW" : "1inch"
        switch twin {
        case .bothOpen, .cowFilledTwinOpen:
            return kitText("Também na \(other), numa ordem separada. As duas podem executar: nesse caso você vende o dobro.")
        case .oneInchFilledCowOpen:
            return kitText("\(otherFilledStillValid). Se não quiser vender o dobro, cancele esta.")
        case .stillValidOnOneInch:
            return kitText("\(otherFilledStillValid). Se não quiser vender o dobro, cancele esta na rede: custa a taxa da rede, mostrada antes de assinar.")
        case .executedTwin:
            return kitText("Executada. A gêmea na \(other) também executou: você vendeu o dobro desta quantidade.")
        case .oneInchClosedChecking:
            return oneInchCancelChecking
        case .oneInchClosedUnprovable:
            return oneInchEndedUnprovable
        case .oneInchEndedMaybeFilled:
            return oneInchEndedMaybeFilled
        case .oneInchCancelledNoProof:
            return oneInchCancelledNoProof
        case .cowCancelledChecking:
            return cowCancelChecking
        case .cowCancelledUnknown:
            return cowCancelUnknown
        }
    }

    /// A da CoW cuja gemea na 1inch fechou so com o bit 0 e sem `OrderFilled` achado (pentest final de 07/12/2026): a rede
    /// nao diz se executou ou se foi cancelada fora deste app. Nada de "vendeu o dobro" sem prova.
    public static let oneInchEndedMaybeFilled = kitText("A gêmea na 1inch foi encerrada na rede: executou, ou foi cancelada fora deste app. Esta ainda vale. Se não quiser vender o dobro, cancele esta.")
    /// A da CoW cuja gemea na 1inch o dono cancelou por este app sem a base da prova (a rede nao respondeu na hora).
    public static let oneInchCancelledNoProof = kitText("Gêmea na 1inch cancelada sem a conferência de que não executou antes. Esta não se edita nem se renova: para mudar, cancele esta e crie de novo.")
    /// A da 1inch cuja gemea na CoW foi cancelada pelo dono, ainda sem a prova de que nao executou antes.
    public static let cowCancelChecking = kitText("Gêmea na CoW cancelada; conferindo se executou antes. Esta ainda vale.")
    /// A da 1inch cuja gemea na CoW foi cancelada na rede sem um cancelamento deste app guardado: sem prova possivel.
    public static let cowCancelUnknown = kitText("A gêmea na CoW foi cancelada na rede, e não dá para saber se executou antes. Confira o saldo. Esta ainda vale.")

    /// A da CoW cuja gemea na 1inch foi cancelada, ainda sem a prova de que nao executou antes (revisao de 07/12/2026).
    public static let oneInchCancelChecking = kitText("Gêmea na 1inch cancelada; conferindo se executou antes. Até lá, esta não se edita nem se renova.")
    /// A da CoW cuja gemea na 1inch foi encerrada fora deste app: sem prova possivel.
    public static let oneInchEndedUnprovable = kitText("A gêmea na 1inch foi encerrada fora deste app, e não dá para provar se executou antes. Esta não se edita nem se renova. Se não quiser vender o dobro, cancele esta.")
    /// "Renovar todas" com "Nas duas": esta ordem vai so para a CoW (`LimitOrderVenue.effective`).
    public static let onlyCoWThisOne = kitText("Esta vai só para a CoW: a 1inch não aceita esta ordem.")
    /// O cancelamento da 1inch saiu, e a gravacao da transacao foi recusada: a prova usa a copia na memoria.
    public static let cancelNotSaved = kitText("O cancelamento saiu, mas este aparelho não conseguiu gravar a transação dele. Até o app fechar, a conferência de que a ordem não executou antes usa a cópia guardada na memória.")
    /// Renovando uma ordem so da 1inch: a faixa dela nao foi achada (nem registro, nem a ordem): nada e montado.
    public static let oldOneInchUnknown = kitText("A ordem antiga da 1inch não foi encontrada neste aparelho, e não dá para conferir se ela executou. A nova não foi montada.")
    /// A prova do cancelamento da 1inch deu certo, e a gravacao dela foi recusada: e refeita na proxima vez.
    public static let proofNotSaved = kitText("A conferência do cancelamento da 1inch deu certo, mas este aparelho não conseguiu gravá-la. Ela é refeita na próxima vez.")
    /// A ordem da 1inch nao saiu do aparelho, e o registro gravado antes do envio nao foi apagado.
    public static let unsentRecordNotRemoved = kitText("A ordem da 1inch não saiu, mas este aparelho não conseguiu apagar o registro dela. Ela pode aparecer em Ordens abertas até vencer, sem poder executar.")

    /// A nota da linha unica das gemeas (`OpenOrderRow.pair`): as etiquetas ja dizem onde, a nota diz o risco.
    public static let pairNote = kitText("Duas ordens separadas, uma em cada livro. As duas podem executar: nesse caso você vende o dobro.")
    /// "Cancelar" na linha das gemeas: as duas, ou so uma. Rotulos que dizem a acao: "Só na CoW" no Renovar quer dizer
    /// "fica na CoW", e no Cancelar seria o contrario.
    public static let cancelBoth = kitText("Cancelar as duas")
    public static let cancelOnlyCoW = kitText("Cancelar só a da CoW")
    public static let cancelOnlyOneInch = kitText("Cancelar só a da 1inch")
    /// O popup de cancelar das gemeas e a folha delas: cada ordem tem a sua revisao e a sua transacao.
    public static let cancelPairExplanation = kitText("São duas ordens, e cada uma tem a sua revisão. A da 1inch só se cancela na rede, com a taxa da rede. A da CoW também é cancelada por uma transação na rede, com a taxa da rede. Depois que cada transação confirmar, aquela ordem não executa mais, e o que não foi vendido continua na sua carteira.")
    /// "Renovar todas": onde a ordem fica.
    public static let onlyCoW = kitText("Só na CoW")
    public static let onlyOneInch = kitText("Só na 1inch")
    public static let both = kitText("Nas duas")
}

/// Uma linha da lista de ordens abertas (pedido do dono, 02/12/2026): as gemeas de uma ordem nas duas numa linha so, com a
/// CoW e a 1inch como etiquetas, enquanto nenhuma executou (o mesmo valor, preco e prazo nas duas). Depois que uma executa,
/// cada uma volta a ter a sua linha, com o aviso e a acao dela.
public enum OpenOrderRow: Sendable, Equatable, Identifiable {
    case single(OpenOrder)
    case pair(cow: OpenOrder, oneInch: OpenOrder)

    public var id: String { lead.id }

    /// A ordem que a linha mostra: nas gemeas, a da CoW (os valores sao os mesmos).
    public var lead: OpenOrder {
        switch self {
        case .single(let order): return order
        case .pair(let cow, _): return cow
        }
    }

    public var orders: [OpenOrder] {
        switch self {
        case .single(let order): return [order]
        case .pair(let cow, let oneInch): return [cow, oneInch]
        }
    }

    /// As etiquetas do livro: so nas redes EVM (no XRP Ledger e na Stellar o livro e o da propria rede). `unfunded`: o
    /// saldo ou a autorizacao deste livro nao cobrem a ordem agora.
    public struct Tag: Sendable, Equatable {
        public let venue: LimitOrderVenue
        public let name: String
        public let unfunded: Bool
    }

    public var tags: [Tag] {
        guard lead.chain.family == .evm else { return [] }
        return orders.map { Tag(venue: $0.venue, name: $0.venue == .oneInch ? "1inch" : "CoW", unfunded: $0.unfunded) }
    }

    /// As linhas, na ordem da lista: as gemeas entram onde aparece a primeira das duas. So se juntam com prova de que sao o
    /// mesmo par (um id aponta para o outro, nos dois sentidos), as duas abertas sem execucao e com a mesma venda: se algo
    /// diferir, cada uma fica na sua linha, com os numeros dela.
    public static func rows(_ orders: [OpenOrder]) -> [OpenOrderRow] {
        var used = Set<String>()
        var rows: [OpenOrderRow] = []
        for order in orders where !used.contains(order.id) {
            if let sibling = partner(of: order, in: orders), !used.contains(sibling.id) {
                let (cow, oneInch) = order.venue == .cow ? (order, sibling) : (sibling, order)
                rows.append(.pair(cow: cow, oneInch: oneInch))
                used.insert(cow.id)
                used.insert(oneInch.id)
            } else {
                rows.append(.single(order))
                used.insert(order.id)
            }
        }
        return rows
    }

    static func partner(of order: OpenOrder, in orders: [OpenOrder]) -> OpenOrder? {
        guard order.twin == .bothOpen, let siblingID = order.siblingID?.lowercased() else { return nil }
        return orders.first { other in
            other.id.lowercased() == siblingID && other.siblingID?.lowercased() == order.id.lowercased() && other.twin == .bothOpen
                && Set([order.venue, other.venue]) == [.cow, .oneInch] && other.chain.id == order.chain.id
                && other.sellAssetID.lowercased() == order.sellAssetID.lowercased()
                && other.buyAssetID.lowercased() == order.buyAssetID.lowercased()
                && other.remainingSell == order.remainingSell && other.minimumBuy == order.minimumBuy
                && sameExpiry(other.expiresAt, order.expiresAt)
        }
    }

    /// O prazo das gemeas e o mesmo (`validTo` das duas); um minuto de folga para o arredondamento de cada livro.
    static func sameExpiry(_ a: Date?, _ b: Date?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (a?, b?): return abs(a.timeIntervalSince(b)) <= 60
        default: return false
        }
    }
}

extension DualLimitTwin {
    /// O cancelamento da CoW na rede que o dono mandou por este app (`TradeSubmission.cowCancels`): a transacao e a base no
    /// registro, para a prova de que a ordem nao executou antes; a prova volta a ser lida. O que a base ja mostrava vendido
    /// entra no registro (so cresce). Igual no iOS e no Android.
    public mutating func note(cowCancel reference: CoWCancelReference) {
        // O cancelamento fora da cadeia (14/12/2026) nao tem `invalidateOrder` a provar: nunca entra aqui como se tivesse.
        guard cowUID.lowercased() == reference.uidText, !reference.isOffchain else { return }
        cowCancelTx = reference.transaction
        cowCancelBase = reference.base
        cowCancelProved = nil
        if let base = reference.base, base.filled != BigUInt.uint256Max, base.filled > cowFilledAmount { cowFilledAmount = base.filled }
    }
}
