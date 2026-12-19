import EscaliburCore
import Foundation

// Ordem limite em dois livros (decisao do dono, 29/11/2026): a mesma venda vai para a CoW e para a 1inch como duas ordens
// gemeas e independentes, com a mesma quantidade, o mesmo preco limite e o mesmo prazo. O dono faz muitas ordens do mesmo
// token em precos e quantidades diferentes (uma escada), entao nao ha regra de saldo inteiro nem de "nenhuma outra ordem
// aberta". O que isto quer dizer, sem promessa:
// 1. Nada na rede amarra as duas. O livro publico da 1inch recusa ordem com predicado, entao a da 1inch nao morre quando a
//    da CoW executa; e para uma conta comum (EOA) nao ha jeito na rede de a da CoW morrer quando a da 1inch executa. As
//    duas podem executar, e entao o dono vende o dobro, ao preco limite ou melhor. A revisao diz isso e pede o aceite.
// 2. O app nao cancela nada sozinho (decisao do dono, 07/12/2026): o dono decide se cancela a outra pela lista (a da CoW
//    como qualquer ordem dela; a da 1inch so na rede, `cancelOrders`, com gas). Ate essa data o dono assinava junto o
//    cancelamento da CoW, que o vigia enviava quando a da 1inch executava; saiu. A checagem de segundo plano
//    (`DualLimitTwin`) as vezes avisa que uma executou, mas sem servidor isso nao e garantido: os textos da tela nao
//    prometem aviso (pedido do dono, 10/12/2026).
// 3. Cada livro so tira ate a autorizacao exata dele e ate o saldo: a autorizacao de cada um e a soma das ordens abertas
//    nele com esta, nunca ilimitada. Sem saldo, a ordem (a da 1inch e inteira, de uma vez) simplesmente nao executa e
//    continua assinada ate vencer (docs/ordem-dupla.md).
// 4. A taxa da 1inch (extensao FeeTaker) vai por cima do preco: quem executa paga o `takingAmount` mais a taxa, e o dono
//    recebe no minimo o `takingAmount` inteiro, ou o preenchimento todo volta (docs/ordem-dupla.md, "A taxa da 1inch").

public enum DualLimitRefusal: Error, Equatable, Sendable {
    /// A rede nao tem a 1inch e a CoW (OneInchProtocol.supportsDual).
    case unsupportedChain
    /// So ordem limite (nao troca imediata nem em partes).
    case notALimitOrder
    /// Comprar a moeda nativa: a CoW entrega nativa e a 1inch entregaria embrulhada; as duas
    /// ordens tem de prometer o mesmo.
    case nativeBuyNotSupported
    /// O contrato da 1inch nao respondeu com codigo nesta rede.
    case routerHasNoCode
    /// A faixa sorteada para a ordem ja tem bit ligado na rede: sorteie outra.
    case slotInUse
    case oneInch(OneInchError)
    case cow(CoWRefusal)
    case plan(EVMPlanError)
}

/// O estado publico do lado da 1inch.
public struct OneInchChainState: Sendable {
    /// A rede, com o gas do approve ao contrato da 1inch em `gasEstimate` e
    /// `destinationHasCode` do contrato da 1inch. O nonce vem do plano todo, nao daqui.
    public let network: EVMNetworkState
    /// `allowance(dono, contrato da 1inch)` do token vendido (o embrulhado, se vende nativo).
    public let allowance: BigUInt
    /// A faixa sorteada para esta ordem (OneInchNonces) e a palavra do invalidador nela na rede
    /// (`bitInvalidatorForOrder(dono, faixa)`), que tem de ser zero.
    public let slot: UInt64
    public let slotWord: BigUInt
    /// Quanto as ordens abertas da 1inch deste dono vendem do mesmo token (as que a rede diz que ainda valem): a
    /// autorizacao exata ao contrato da 1inch e esta soma mais a ordem nova.
    public let openSellTotal: BigUInt
    /// Os termos da taxa da 1inch para o par (`OneInchClient.feeTerms`, do `/fee-info` no momento do
    /// plano), ja conferidos: taxa no teto, sem integrador. O contrato e quem recebe a taxa sao os compilados.
    public let fee: OneInchFeeTerms

    public init(network: EVMNetworkState, allowance: BigUInt, slot: UInt64, slotWord: BigUInt, openSellTotal: BigUInt, fee: OneInchFeeTerms) {
        self.network = network
        self.allowance = allowance
        self.slot = slot
        self.slotWord = slotWord
        self.openSellTotal = openSellTotal
        self.fee = fee
    }
}

/// Os nonces da 1inch. O contrato guarda, por dono, palavras de 256 bits (faixa = nonce >> 8); a
/// ordem sem execucao parcial usa o bit `nonce & 0xff` da faixa, que liga quando ela e preenchida
/// e tambem quando e cancelada. Para a rede provar qual dos dois aconteceu, cada ordem da
/// Escalibur tem uma faixa so dela, sorteada, e usa o bit 0:
///   - preenchida: so o bit 0 ligado (o `cancelOrder` avulso, fora deste app, da a mesma palavra: a prova de
///     execucao e o evento `OrderFilled`, nunca a palavra sozinha);
///   - cancelada pelo dono: bits 0 e 1 ligados (o cancelamento sempre liga os dois, na mesma
///     transacao, por `cancelOrders`).
/// Nada fica guardado no aparelho (serve a fria, que nao guarda nada): a faixa vem da propria ordem.
public enum OneInchNonces {
    /// A faixa vai de 1 a 2^32 - 1 (o nonce da 1inch tem 40 bits).
    public static let slotRange: ClosedRange<UInt64> = 1...(UInt64(1) << 32 - 1)

    /// Uma faixa sorteada pela fonte segura do sistema (SecureRandom, o SecRandomCopyBytes), a unica do app.
    public static func randomSlot() throws -> UInt64 {
        for _ in 0..<8 {
            let bytes = try SecureRandom.bytes(4)
            let slot = bytes.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            if slotRange.contains(slot) { return slot }
        }
        throw OneInchError.invalidTraits
    }

    public static func nonce(slot: UInt64) -> UInt64 { slot << 8 }
    public static func slot(ofNonce nonce: UInt64) -> UInt64 { nonce >> 8 }

    public enum SlotState: Sendable, Equatable {
        /// Bit 0 desligado: a ordem ainda pode ser preenchida.
        case open
        /// So o bit 0: preenchida, ou cancelada por um `cancelOrder(makerTraits, hash)` avulso (pelo site da 1inch), que liga
        /// o mesmo bit sem `OrderFilled`. A palavra sozinha nao prova execucao (pentest final de 07/12/2026): quem afirma
        /// "executou" procura o `OrderFilled` da ordem nas duas fontes. Para o refazer vale o lado seguro: nao refaz.
        case filled
        /// Bits 0 e 1: o dono cancelou pela Escalibur.
        case cancelled
        /// Bit 0 ligado com outros bits: encerrada por fora da Escalibur (outra carteira com a mesma
        /// frase). Nao prova preenchimento.
        case endedElsewhere
    }

    /// O que a palavra da faixa diz da ordem que usa o bit 0 dela.
    public static func state(ofWord word: BigUInt) -> SlotState {
        guard word % 2 == 1 else { return .open }
        if word == 1 { return .filled }
        if word == 3 { return .cancelled }
        return .endedElsewhere
    }

    static let cancelOrdersFunction = try! ABIFunction("cancelOrders(uint256[],bytes32[])")

    /// Os traits do marcador de cancelamento: so o nonce `faixa << 8 | 1`, sem bandeiras (sem
    /// `allowMultipleFills`, o contrato usa o invalidador por bits e liga o bit 1 da faixa).
    static func markerTraits(slot: UInt64) -> BigUInt {
        BigUInt(slot << 8 | 1).shiftedLeft(by: OneInchProtocol.nonceOrEpochOffset)
    }

    /// `cancelOrders` de varias ordens numa transacao: para cada uma, os traits dela (liga o bit 0)
    /// e o marcador (liga o bit 1).
    public static func cancelCall(orders: [(traits: BigUInt, hash: [UInt8])]) throws -> [UInt8] {
        guard !orders.isEmpty, orders.count <= maxPerCancellation else { throw OneInchError.invalidTraits }
        var traits = [ABIValue]()
        var hashes = [ABIValue]()
        for order in orders {
            guard order.hash.count == 32 else { throw OneInchError.invalidTraits }
            let slot = slot(ofNonce: OneInchProtocol.nonce(ofTraits: order.traits))
            guard slotRange.contains(slot) else { throw OneInchError.invalidTraits }
            traits += [.uint(order.traits), .uint(markerTraits(slot: slot))]
            hashes += [.fixedBytes(order.hash), .fixedBytes(order.hash)]
        }
        return try cancelOrdersFunction.encodeCall([.array(traits), .array(hashes)])
    }

    /// 62: acima disso a chamada passa de 8.192 bytes e a Escalibur Cold recusa (firmware, revisao do cancelOrders).
    public static let maxPerCancellation = 62
}

extension OneInchOrder {
    /// Uma ordem da 1inch, so nela ou gemea de uma da CoW (a mesma forma): a extensao FeeTaker sem predicado, um
    /// preenchimento so, inteiro. O `salt`: os 96 bits de cima de keccak(semente da ordem), os 160 de baixo de keccak(extensao).
    public init(solo intent: CoWLimitOrderIntent, sellToken: EVMAddress, buyToken: EVMAddress, validTo: UInt32, nonce: UInt64,
                fee: OneInchFeeTerms) throws {
        guard OneInchProtocol.supports(intent.chain) else { throw OneInchError.unsupportedChain }
        let traits = try OneInchProtocol.makerTraits(expiration: UInt64(validTo), nonce: nonce)
        let ext = try OneInchProtocol.feeExtension(chain: intent.chain, receiver: intent.owner, terms: fee)
        self.init(chain: intent.chain,
                  salt: OneInchProtocol.salt(extension: ext, seed: Self.soloSeed(owner: intent.owner, sellToken: sellToken, buyToken: buyToken,
                                                                                  making: intent.sellAmount, taking: intent.buyAmount, traits: traits)),
                  maker: intent.owner, receiver: OneInchProtocol.feeTaker,
                  makerAsset: sellToken, takerAsset: buyToken, makingAmount: intent.sellAmount, takingAmount: intent.buyAmount,
                  makerTraits: traits, extensionData: ext)
    }

    /// A semente do `salt`: "escalibur-1inch-solo", dono, tokens, valores e traits (com a faixa sorteada, entao duas ordens
    /// iguais da escada tem salts diferentes). A mesma na gemea de uma ordem nas duas.
    public static func soloSeed(owner: EVMAddress, sellToken: EVMAddress, buyToken: EVMAddress, making: BigUInt, taking: BigUInt, traits: BigUInt) -> [UInt8] {
        Array("escalibur-1inch-solo".utf8) + owner.bytes + sellToken.bytes + buyToken.bytes
            + (making.bigEndianBytes(padTo: 32) ?? []) + (taking.bigEndianBytes(padTo: 32) ?? [])
            + (traits.bigEndianBytes(padTo: 32) ?? [])
    }
}

extension OneInchProtocol {
    /// A regra da mensagem tipada da 1inch: dominio e tipo compilados, e o conteudo igual a ordem
    /// montada, que tem de passar na conferencia da Escalibur (`checkSolo`). A extensao nao entra na
    /// mensagem; o `salt` a amarra (os 160 bits de baixo sao os de keccak(extensao)), entao conferir o
    /// `salt` e conferir a extensao inteira: a FeeTaker, o dono como recebedor final, a taxa e a falta de predicado.
    static func orderRule(order: OneInchOrder) -> EIP712Rule {
        EIP712Rule(
            chain: order.chain, verifyingContract: router, primaryType: "Order",
            encodedType: orderEncodedType, domainName: domainName, domainVersion: domainVersion
        ) { message, owner in
            func text(_ key: String) -> String? {
                switch message[key] {
                case .string(let value)?, .number(let value)?: return value
                default: return nil
                }
            }
            guard (try? order.checkSolo(owner: owner)) != nil,
                  text("maker").flatMap({ try? EVMAddress($0) }) == owner,
                  text("receiver").flatMap({ try? EVMAddress($0) }) == OneInchProtocol.feeTaker,
                  order.receiver == OneInchProtocol.feeTaker, order.maker == owner,
                  text("makerAsset").flatMap({ try? EVMAddress($0) }) == order.makerAsset,
                  text("takerAsset").flatMap({ try? EVMAddress($0) }) == order.takerAsset,
                  text("makingAmount") == order.makingAmount.decimalString,
                  text("takingAmount") == order.takingAmount.decimalString,
                  text("makerTraits") == order.makerTraits.decimalString,
                  text("salt") == order.salt.decimalString
            else { throw EIP712Error.notAllowlisted }
        }
    }
}

/// O plano do lado da 1inch: approve exato ao contrato da 1inch (se preciso) e a ordem assinada.
public struct OneInchLimitOrderPlan: Sendable {
    public let signingPlan: SigningPlan
    public let order: OneInchOrder
    public let orderHash: [UInt8]
    /// O UID da gemea na CoW, ou nil na ordem so da 1inch. So registro: nada na ordem assinada aponta para ela.
    public let cowUID: [UInt8]?
    /// A taxa de cada transacao deste lado (a autorizacao ao contrato da 1inch, uma ou duas), na ordem delas.
    public var feeQuotes: [EVMFeeQuote] = []
}

public struct DualLimitOrderPlan: Sendable {
    public let cow: CoWLimitOrderPlan
    public let oneInch: OneInchLimitOrderPlan
    /// Tudo para assinar de uma vez, nesta ordem: as transacoes da CoW (autorizacao, embrulho), a autorizacao a 1inch, a
    /// ordem da CoW e a da 1inch. Os nonces ja seguem essa ordem. Nada mais: nenhum cancelamento vai junto.
    public let signingPlan: SigningPlan

    /// Quantas mensagens assinadas fecham o plano: as duas ordens.
    public static let messageCount = 2
    /// Quantas transacoes vao a rede antes das ordens (todas as que nao sao mensagem assinada).
    public var prerequisiteCount: Int { signingPlan.transactions.count - Self.messageCount }
    public var cowSignatureIndex: Int { signingPlan.transactions.count - Self.messageCount }
    public var oneInchSignatureIndex: Int { signingPlan.transactions.count - Self.messageCount + 1 }
}

/// Onde a ordem limite vai: so na CoW (como sempre), so na 1inch, ou nas duas (duas ordens gemeas e independentes).
public enum LimitOrderVenue: String, Sendable, CaseIterable, Codable {
    case cow, oneInch, both

    /// O livro de uma ordem limite nova antes de o dono escolher: nas duas (pedido do dono, 07/12/2026). O livro que vale de
    /// fato e sempre o de `effective`.
    public static let preferred: LimitOrderVenue = .both

    /// Os livros que a escolha oferece para esta ordem, o mesmo no iOS e no Android. So a CoW: a Escalibur Cold com firmware
    /// anterior a 2.13.1.6 (`cold`: quem chama passa a fria que ainda nao monta a 1inch, `ColdBatch.signsOneInch`), a rede sem a 1inch (`OneInchProtocol.supports`), e a edicao de uma
    /// ordem aberta (editar substitui uma ordem so da CoW). Nas duas: a rede com as duas (`supportsDual`) e a compra que nao e
    /// a moeda nativa (`DualLimitRefusal.nativeBuyNotSupported`). So na 1inch: tambem a venda que nao e a nativa (a 1inch
    /// nao embrulha). Sem par escolhido, conta como token.
    ///
    /// `support`: o que os livros disseram deste par (`LimitOrderPairSupport`). A CoW que nao negocia o token sai, e com
    /// ela "Nas duas"; o token comprado que cobra taxa em cada transferencia nao tem livro nenhum (lista vazia: a tela nao
    /// oferece ordem limite, e o motor recusa). Desde 15/12/2026, a 1inch tambem sai sozinha: o comprado fora da lista com
    /// taxa (ou sem a sonda responder) e a CoW cotando, so a CoW (`oneInchTrades`).
    public static func options(chain: Chain, sell: Asset?, buy: Asset?, cold: Bool, editing: Bool = false,
                               support: LimitOrderPairSupport = .open) -> [LimitOrderVenue] {
        let cowTrades = support.cowTrades
        guard !cold, !editing, OneInchProtocol.supports(chain) else { return cowTrades ? [.cow] : [] }
        let nativeBuy = buy?.kind == .native
        let nativeSell = sell?.kind == .native
        var out: [LimitOrderVenue] = []
        if cowTrades, support.oneInchTrades, OneInchProtocol.supportsDual(chain), !nativeBuy { out.append(.both) }
        if support.oneInchTrades, !nativeBuy, !nativeSell { out.append(.oneInch) }
        return out + (cowTrades ? [.cow] : [])
    }

    /// O livro que a ordem usa de fato: o escolhido, se esta ordem o aceita (`options`); senao, so a CoW. A tela marca este,
    /// nunca "Nas duas" quando a ordem iria so para a CoW.
    /// Com a CoW fora deste par (`support`), o primeiro livro que sobra; sem livro nenhum, a CoW, que o motor recusa (a
    /// tela nao deixa criar: `options` vazio).
    public static func effective(_ chosen: LimitOrderVenue, chain: Chain, sell: Asset?, buy: Asset?, cold: Bool,
                                 editing: Bool = false, support: LimitOrderPairSupport = .open) -> LimitOrderVenue {
        let offered = options(chain: chain, sell: sell, buy: buy, cold: cold, editing: editing, support: support)
        return offered.contains(chosen) ? chosen : (support.cowTrades ? .cow : offered.first ?? .cow)
    }
}

/// O que os livros da ordem limite dizem de um par, antes de qualquer assinatura (pedido do dono em 08/12/2026: a ordem de
/// compra de um token que a CoW nao negocia so falhava depois de ele assinar e pagar as autorizacoes).
public enum LimitOrderPairSupport: String, Sendable, Codable, Equatable {
    /// Nada a dizer: os livros da rede valem (ou a consulta nao respondeu, e tudo segue como antes).
    case open
    /// A CoW recusa o token (lista de bloqueio dela, ou a simulacao dela). A 1inch pode.
    case cowRefuses
    /// A CoW recusa, e o token VENDIDO cobra taxa em cada transferencia: na 1inch o tomador recebe menos do que a ordem
    /// diz, e so preenche se o preco cobrir a taxa.
    case transferFeeOnSell
    /// A CoW recusa, e o token COMPRADO cobra taxa em cada transferencia: a FeeTaker da 1inch recebe menos do que repassa,
    /// e o preenchimento reverte (`TransferFeeProbe`). Nenhum livro executa.
    /// Tambem sem pergunta a ninguem: o token da lista do app que cobra taxa (`TokenRegistry.transferFeeContracts`), o
    /// mesmo para todo dono (15/12/2026).
    case transferFee
    /// O token COMPRADO esta fora da lista do app e a sonda da taxa nao respondeu (rede que falhou, fontes que discordam,
    /// sem par para medir), com a CoW recusando ou sem resposta (15/12/2026). Antes a duvida virava `cowRefuses` e a ordem
    /// saia na 1inch, que nunca executa com a taxa: nenhum livro ate a sonda responder, e a resposta nunca e guardada.
    case transferFeeUnchecked
    /// O comprado fora da lista do app cobra taxa (a sonda mediu) e a CoW cota o par (15/12/2026): a 1inch nunca executa,
    /// a CoW sim. So a CoW, com o aviso.
    case transferFeeCoWOnly
    /// O comprado fora da lista, a sonda sem resposta agora e a CoW cotando (15/12/2026): so a CoW ate a sonda responder
    /// (a tela pergunta de novo, `checksAgain`; nada e guardado).
    case transferFeeUncheckedCoWOnly
    /// O comprado fora da lista numa rede onde a sonda nao existe na carteira (sem a v2, `TransferFeeProbe.Answer`), e a
    /// CoW sem cotar (15/12/2026): nenhum livro, e tentar de novo nao muda.
    case transferFeeUncheckable
    /// O mesmo para o token sem par v2 com a moeda embrulhada (ou com tao pouco no par que a sonda nao mede).
    case transferFeeUncheckableToken
    /// A sonda nunca responde para este comprado (a rede ou o token, como os dois acima), mas a CoW cota: so a CoW.
    case transferFeeUncheckableCoWOnly

    /// A CoW executa a ordem deste par (15/12/2026): o de sempre, e os casos "so a CoW" do comprado com taxa ou sem medida.
    public var cowTrades: Bool {
        switch self {
        case .open, .transferFeeCoWOnly, .transferFeeUncheckedCoWOnly, .transferFeeUncheckableCoWOnly: return true
        case .cowRefuses, .transferFeeOnSell, .transferFee, .transferFeeUnchecked, .transferFeeUncheckable, .transferFeeUncheckableToken: return false
        }
    }

    /// A 1inch pode executar a ordem deste par: nunca com o comprado que cobra taxa ou sem a taxa conferida.
    public var oneInchTrades: Bool {
        switch self {
        case .open, .cowRefuses, .transferFeeOnSell: return true
        default: return false
        }
    }

    /// A sonda nao respondeu agora e pode responder na proxima: a tela pergunta de novo (iOS e Android). Os casos
    /// permanentes (`transferFeeUncheckable...`) nao.
    public var checksAgain: Bool { self == .transferFeeUnchecked || self == .transferFeeUncheckedCoWOnly }

    /// Editar e Renovar, antes de cancelar a ordem antiga: a CoW nao respondeu se negocia o par da ordem nova. A antiga
    /// nao e cancelada (o mesmo texto no iOS e no Android).
    public static let unanswered = kitText("Não deu para conferir com a CoW agora. Tente de novo.")

    /// A tela ainda espera a resposta dos livros para este par e o botao nao cria a ordem limite (15/12/2026): so quando
    /// o token comprado esta fora da lista do app ou e da lista que cobra taxa. Os pares comuns da lista seguem como antes
    /// (o botao nao espera). A mesma regra no iOS e no Android.
    public static func awaitsAnswer(chain: Chain?, buy: Asset?) -> Bool {
        guard let chain, chain.family == .evm, let buy, buy.chainID == chain.id, case .token(let contract) = buy.kind else { return false }
        return TokenRegistry.find(chainID: chain.id, contract: contract) == nil
            || TokenRegistry.chargesTransferFee(chainID: chain.id, contract: contract)
    }

    /// O aviso da tela e a recusa do motor; `nil` sem nada a dizer. Nos tres "so pela CoW" de um comprado que cobra (ou pode
    /// cobrar) taxa, a frase do minimo antes da taxa do token (pentest de 15/12/2026, B7). `oneInchOffered`: "So 1inch" esta entre as opcoes
    /// desta ordem (`LimitOrderVenue.options`).
    public func notice(oneInchOffered: Bool) -> String? {
        switch self {
        case .open:
            return nil
        case .transferFee:
            return kitText("Este token cobra taxa em cada transferência. A CoW e a 1inch não executam ordem limite de compra dele. Para comprar, use a troca imediata.")
        case .transferFeeUnchecked:
            return kitText("Não deu para conferir se este token cobra taxa na transferência. Tente de novo.")
        case .transferFeeCoWOnly:
            return kitText("Este token cobra taxa em cada transferência. A 1inch não executa ordem limite com ele, então a ordem vai só pela CoW. O mínimo mostrado é antes da taxa do próprio token: pode chegar menos que ele.")
        case .transferFeeUncheckedCoWOnly:
            return kitText("Não deu para conferir se este token cobra taxa na transferência. Enquanto isso, a ordem vai só pela CoW. O mínimo mostrado é antes da taxa do próprio token: pode chegar menos que ele.")
        case .transferFeeUncheckable:
            return kitText("Nesta rede a carteira não consegue conferir se este token cobra taxa na transferência, então não cria ordem limite de compra dele. Use a troca imediata.")
        case .transferFeeUncheckableToken:
            return kitText("Para este token a carteira não consegue conferir se ele cobra taxa na transferência, então não cria ordem limite de compra dele. Use a troca imediata.")
        case .transferFeeUncheckableCoWOnly:
            return kitText("A carteira não consegue conferir se este token cobra taxa na transferência, então a ordem de compra dele vai só pela CoW. O mínimo mostrado é antes da taxa do próprio token: pode chegar menos que ele.")
        case .transferFeeOnSell:
            return oneInchOffered
                ? kitText("Este token cobra taxa em cada transferência, então a ordem vai só pela 1inch. Ela executa quando o preço passar um pouco do seu, o bastante para cobrir essa taxa.")
                : kitText("Este token cobra taxa em cada transferência. A CoW não negocia com ele. Use a troca imediata.")
        case .cowRefuses:
            return oneInchOffered
                ? kitText("A CoW não negocia este token. A ordem pode ir só pela 1inch.")
                : kitText("A CoW não negocia este token. Use a troca imediata.")
        }
    }

    /// O aviso de `notice` vai em cautela (amarelo), nao em falha (vermelho): o token vendido cobra taxa na transferencia e
    /// a 1inch esta entre as opcoes, entao a ordem sai e so espera o preco cobrir a taxa (pedido do dono, 13/12/2026). Os
    /// outros avisos seguem em falha. A cor sai daqui nas duas plataformas, nunca do texto. Nao muda o que a tela deixa criar.
    /// Os casos "so a CoW" (15/12/2026) tambem: a ordem sai pela CoW.
    public func noticeIsCaution(oneInchOffered: Bool) -> Bool {
        (self == .transferFeeOnSell && oneInchOffered) || (cowTrades && self != .open)
    }
}

public enum DualLimitPlanner {
    /// As duas ordens da mesma venda. A da CoW e montada pelo `CoWPlanner` de sempre (mesmas conferencias, a autorizacao
    /// exata na soma das ordens abertas na CoW com esta); a da 1inch e uma ordem so da 1inch com os mesmos valores e o mesmo
    /// prazo (a autorizacao exata na soma das abertas na 1inch com esta). Nenhuma das duas sabe da outra na rede.
    /// `backgroundWatch`: a carteira entra na checagem de segundo plano (a carteira com passphrase nao entra; no iPhone, so
    /// com a atualizacao em segundo plano ligada). Nao muda mais o texto da revisao: ela nao promete aviso em nenhum caso
    /// (pedido do dono, 10/12/2026).
    public static func plan(
        walletID: UUID, account: EVMAccount, intent: CoWLimitOrderIntent, cowState: CoWChainState,
        oneInchState: OneInchChainState, backgroundWatch: Bool = true, speed: EVMFeeSpeed = .normal,
        now: Date = .now
    ) throws -> DualLimitOrderPlan {
        let chain = intent.chain
        guard OneInchProtocol.supportsDual(chain) else { throw DualLimitRefusal.unsupportedChain }
        guard intent.style == .limit else { throw DualLimitRefusal.notALimitOrder }
        guard intent.buy.contract != nil else { throw DualLimitRefusal.nativeBuyNotSupported }
        // As duas juntas nascem agora, com o prazo contado de agora: o exato e so da gemea criada depois.
        guard intent.exactValidTo == nil else { throw DualLimitRefusal.cow(.validityOutOfRange) }

        // A CoW como qualquer ordem dela: com outras abertas no mesmo token (a escada), a autorizacao ao VaultRelayer e a
        // soma exata, e a soma tem de caber no saldo.
        let cow: CoWLimitOrderPlan
        do {
            cow = try CoWPlanner.planLimitOrder(walletID: walletID, account: account, intent: intent, state: cowState,
                                                stackingConfirmed: true, speed: speed, now: now)
        } catch let refusal as CoWRefusal {
            throw DualLimitRefusal.cow(refusal)
        }
        // A 1inch como a ordem so dela: a soma das abertas nela com esta tem de caber no saldo (com o embrulho deste plano,
        // vendendo a nativa), e a autorizacao ao contrato da 1inch e essa soma, exata.
        let oneInchTotal = oneInchState.openSellTotal + intent.sellAmount
        let available = cowState.sellToken.balance + (intent.sell.isNative ? intent.sellAmount : 0)
        guard available >= oneInchTotal else {
            throw DualLimitRefusal.cow(.insufficientBalance(needed: oneInchTotal, available: available))
        }
        let oneInch = try planOneInch(
            walletID: walletID, account: account, intent: intent, state: oneInchState, cowPlan: cow,
            tokenHasCode: cowState.sellToken.contractHasCode, approvalTotal: oneInchTotal, speed: speed, now: now
        )
        // A taxa maxima das transacoes dos dois lados, mais o valor embrulhado, cabe no saldo
        // nativo (o CoWPlanner conferiu so o lado dele).
        let evm = (cow.signingPlan.transactions + oneInch.signingPlan.transactions).compactMap { $0 as? EVMTransaction }
        let needed = evm.reduce(BigUInt()) { $0 + $1.fee.maxPerGas * BigUInt($1.gasLimit) + $1.value }
            + (oneInchState.network.l1DataFee ?? 0) * BigUInt(evm.count)
        guard cowState.network.nativeBalance >= needed else {
            throw DualLimitRefusal.plan(.insufficientNativeBalance(needed: needed, available: cowState.network.nativeBalance))
        }
        let cowTx = cow.signingPlan.transactions
        let oneTx = oneInch.signingPlan.transactions
        let transactions: [any SignableTransaction] = Array(cowTx.dropLast()) + Array(oneTx.dropLast())
            + [cowTx[cowTx.count - 1], oneTx[oneTx.count - 1]]
        // Os nonces das transacoes seguem em sequencia (a 1inch ja comeca depois da CoW).
        let nonces = transactions.compactMap { ($0 as? EVMTransaction)?.nonce }
        guard nonces == nonces.sorted(), Set(nonces).count == nonces.count,
              nonces.isEmpty || nonces.last! - nonces.first! == UInt64(nonces.count - 1)
        else { throw DualLimitRefusal.plan(.nonceSourcesDisagree) }
        let review = dualReview(intent: intent, cow: cow.signingPlan.review, oneInch: oneInch.signingPlan.review,
                                transactionCount: transactions.count, backgroundWatch: backgroundWatch, feeQuotes: cow.feeQuotes + oneInch.feeQuotes)
        let signing = SigningPlan(walletID: walletID, chain: chain, review: review, transactions: transactions, createdAt: now)
        return DualLimitOrderPlan(cow: cow, oneInch: oneInch, signingPlan: signing)
    }

    /// A gemea na CoW criada depois para uma ordem que ja esta aberta so na 1inch (pedido do dono, 14/12/2026): uma ordem da
    /// CoW como qualquer outra (`CoWPlanner.planLimitOrder`, com a autorizacao exata na soma das abertas nela), com o prazo da
    /// ordem da 1inch (`intent.exactValidTo`) e a revisao que diz que as duas podem executar, com o aceite da ordem nas duas.
    /// `oneInch`: a ordem que ja existe, refeita do registro local; a venda, o minimo, o prazo e o dono tem de ser os dela.
    /// Quem chama ja conferiu na rede que a faixa dela esta aberta.
    public static func planCoWTwin(
        walletID: UUID, account: EVMAccount, intent: CoWLimitOrderIntent, state: CoWChainState, oneInch: OneInchOrder,
        speed: EVMFeeSpeed = .normal, now: Date = .now
    ) throws -> CoWLimitOrderPlan {
        guard OneInchProtocol.supportsDual(intent.chain) else { throw DualLimitRefusal.unsupportedChain }
        guard intent.style == .limit else { throw DualLimitRefusal.notALimitOrder }
        guard intent.buy.contract != nil, !intent.sell.isNative else { throw DualLimitRefusal.nativeBuyNotSupported }
        guard let exact = intent.exactValidTo else { throw DualLimitRefusal.cow(.validityOutOfRange) }
        do { try oneInch.checkSolo(owner: account.address) } catch let error as OneInchError { throw DualLimitRefusal.oneInch(error) }
        let plan: CoWLimitOrderPlan
        do {
            plan = try CoWPlanner.planLimitOrder(walletID: walletID, account: account, intent: intent, state: state,
                                                 stackingConfirmed: true, speed: speed, now: now)
        } catch let refusal as CoWRefusal {
            throw DualLimitRefusal.cow(refusal)
        }
        // A mesma venda dos dois lados: tokens, quantidade, minimo, prazo e o dono como destinatario (como em `planOneInch`).
        let cow = plan.order
        guard cow.sellToken == oneInch.makerAsset, cow.buyToken == oneInch.takerAsset, cow.sellAmount == oneInch.makingAmount,
              cow.buyAmount == oneInch.takingAmount, cow.validTo == exact,
              UInt64(cow.validTo) == OneInchProtocol.expiration(ofTraits: oneInch.makerTraits), cow.receiver == account.address
        else { throw DualLimitRefusal.oneInch(.unexpectedTraits) }
        let base = plan.signingPlan.review
        let joined = PlanReview(
            kind: base.kind, title: base.title, lines: base.lines + [alsoOnOneInchLine], warnings: base.warnings,
            transactionCount: base.transactionCount, recipient: base.recipient, recipientTag: base.recipientTag,
            outgoing: base.outgoing, incomingMinimum: base.incomingMinimum, beneficiary: base.beneficiary
        )
        // Um plano novo, com a revisao da gemea: as mesmas transacoes, a mesma ordem e a mesma hora do plano da CoW.
        let signing = SigningPlan(walletID: walletID, chain: intent.chain, review: addedTwinReview(joined, intent: intent),
                                  transactions: plan.signingPlan.transactions, createdAt: plan.signingPlan.createdAt)
        return CoWLimitOrderPlan(signingPlan: signing, order: plan.order, owner: plan.owner, uid: plan.uid, appData: plan.appData,
                                 feeQuotes: plan.feeQuotes)
    }

    /// A ordem so da 1inch.
    ///
    /// `twinOfCoW`: a gemea criada depois para uma ordem que ja esta aberta na CoW (pedido do dono, 14/12/2026): o UID dela. A
    /// ordem da 1inch sai com o prazo dela (`intent.exactValidTo`, o mesmo segundo do UID), e a revisao diz que as duas podem
    /// executar, com o aceite da ordem nas duas. Quem chama ja conferiu, na CoW e na rede, que a ordem da CoW esta aberta,
    /// sem nada executado, com esta venda e este minimo.
    public static func planSolo(
        walletID: UUID, account: EVMAccount, intent: CoWLimitOrderIntent, state: OneInchChainState,
        sellTokenState: EVMTokenState, twinOfCoW: [UInt8]? = nil, speed: EVMFeeSpeed = .normal, now: Date = .now
    ) throws -> OneInchLimitOrderPlan {
        guard OneInchProtocol.supports(intent.chain) else { throw DualLimitRefusal.unsupportedChain }
        guard intent.style == .limit else { throw DualLimitRefusal.notALimitOrder }
        guard intent.buy.contract != nil, !intent.sell.isNative else { throw DualLimitRefusal.nativeBuyNotSupported }
        if let twinOfCoW {
            guard OneInchProtocol.supportsDual(intent.chain) else { throw DualLimitRefusal.unsupportedChain }
            // O prazo exato e o do UID, deste dono, com tempo de sobra.
            guard let exact = intent.exactValidTo, CoWProtocol.validTo(ofUID: twinOfCoW) == exact,
                  CoWProtocol.owner(ofUID: twinOfCoW) == account.address,
                  CoWLimitOrderIntent.acceptsExactValidTo(exact, now: now) else { throw DualLimitRefusal.cow(.validityOutOfRange) }
        } else {
            // Sem gemea, o prazo conta de agora: o exato so existe para a gemea criada depois.
            guard intent.exactValidTo == nil else { throw DualLimitRefusal.cow(.validityOutOfRange) }
        }
        let approvalTotal = state.openSellTotal + intent.sellAmount
        guard sellTokenState.balance >= approvalTotal else {
            throw DualLimitRefusal.cow(.insufficientBalance(needed: approvalTotal, available: sellTokenState.balance))
        }
        return try planOneInch(walletID: walletID, account: account, intent: intent, state: state, cowPlan: nil,
                               existingCoWUID: twinOfCoW, tokenHasCode: sellTokenState.contractHasCode, approvalTotal: approvalTotal,
                               speed: speed, now: now)
    }

    /// `approvalTotal`: a autorizacao exata ao contrato da 1inch, a soma das ordens abertas nela com esta.
    /// `existingCoWUID`: a gemea criada depois para uma ordem que ja esta na CoW (`planSolo`, `twinOfCoW`), nunca junto com
    /// `cowPlan`.
    static func planOneInch(
        walletID: UUID, account: EVMAccount, intent: CoWLimitOrderIntent, state: OneInchChainState, cowPlan: CoWLimitOrderPlan?,
        existingCoWUID: [UInt8]? = nil, tokenHasCode: Bool, approvalTotal: BigUInt, speed: EVMFeeSpeed, now: Date
    ) throws -> OneInchLimitOrderPlan {
        guard cowPlan == nil || existingCoWUID == nil else { throw DualLimitRefusal.plan(.chainMismatch) }
        let chain = intent.chain
        guard state.network.chain.id == chain.id else { throw DualLimitRefusal.plan(.chainMismatch) }
        guard state.network.destinationHasCode else { throw DualLimitRefusal.routerHasNoCode }
        guard OneInchNonces.slotRange.contains(state.slot) else { throw DualLimitRefusal.slotInUse }
        guard state.slotWord.isZero else { throw DualLimitRefusal.slotInUse }
        let nonce = OneInchNonces.nonce(slot: state.slot)
        let order: OneInchOrder
        let sellToken: EVMToken
        do {
            guard let buy = intent.buy.contract, let token = intent.orderSellToken else { throw DualLimitRefusal.nativeBuyNotSupported }
            // A gemea vence junto com a da CoW (o mesmo `validTo`); so na 1inch, o prazo conta de agora.
            // A gemea criada depois: o prazo da ordem que ja esta na CoW (`existingCoWUID`, conferido em `planSolo`).
            let validTo = cowPlan?.order.validTo ?? (existingCoWUID != nil ? intent.exactValidTo : nil)
                ?? UInt32(min(Double(UInt32.max), (now.timeIntervalSince1970 + intent.validFor).rounded(.down)))
            order = try OneInchOrder(solo: intent, sellToken: token.contract, buyToken: buy, validTo: validTo, nonce: nonce, fee: state.fee)
            try order.checkSolo(owner: account.address)
            if let cow = cowPlan?.order {
                // A mesma venda dos dois lados: tokens, quantidade, minimo, prazo e o dono como destinatario.
                guard cow.sellToken == order.makerAsset, cow.buyToken == order.takerAsset, cow.sellAmount == order.makingAmount,
                      cow.buyAmount == order.takingAmount, UInt64(cow.validTo) == OneInchProtocol.expiration(ofTraits: order.makerTraits),
                      cow.receiver == account.address
                else { throw OneInchError.unexpectedTraits }
            }
            guard let token = intent.orderSellToken, token.contract == order.makerAsset else { throw OneInchError.unexpectedTraits }
            sellToken = token
        } catch let error as OneInchError {
            throw DualLimitRefusal.oneInch(error)
        }

        // Os nonces das transacoes deste lado vem depois das da CoW.
        var transactions = [any SignableTransaction]()
        var feeQuotes = [EVMFeeQuote]()
        let firstNonce: UInt64
        do {
            let cowTransactions = cowPlan?.signingPlan.transactions.filter { $0 is EVMTransaction }.count ?? 0
            firstNonce = try EVMFeeCalculator.nonce(state.network) + UInt64(cowTransactions)
            let total = approvalTotal
            if state.allowance != total {
                let shifted = EVMNetworkState(
                    chain: state.network.chain, pendingNonces: [firstNonce, firstNonce], localNextNonce: nil, localPendingCount: 0,
                    baseFeePerGas: state.network.baseFeePerGas, priorityFees: state.network.priorityFees,
                    gasEstimate: state.network.gasEstimate, l1DataFee: state.network.l1DataFee,
                    nativeBalance: state.network.nativeBalance, destinationHasCode: true
                )
                let approve = try EVMPlanner.planApprove(
                    walletID: walletID, account: account, token: sellToken, spender: OneInchProtocol.router,
                    amount: .exact(total), state: shifted,
                    tokenState: EVMTokenState(contractHasCode: tokenHasCode, balance: total, allowance: state.allowance),
                    policy: EVMCallPolicy(approvedSpenders: [OneInchProtocol.router]), speed: speed, now: now
                )
                transactions += approve.transactions
                // A mesma taxa com que `planApprove` montou cada transacao (o mesmo estado e a mesma velocidade): a revisao
                // mostra o que a autorizacao custa.
                let quote = try EVMFeeCalculator.quote(chain: chain, state: shifted, speed: speed, format: .eip1559, plainTransfer: false)
                feeQuotes = Array(repeating: quote, count: approve.transactions.count)
            }
        } catch let error as EVMPlanError {
            throw DualLimitRefusal.plan(error)
        }

        let message = try EIP712ValidatedMessage(
            order.typedData(), chain: chain, account: account, allowlist: [OneInchProtocol.orderRule(order: order)]
        )
        guard message.digest == (try order.orderHash()) else { throw DualLimitRefusal.oneInch(.unexpectedTraits) }
        transactions.append(message)

        let review = oneInchReview(intent: intent, order: order, owner: account.address, fee: state.fee, sellToken: sellToken,
                                   approves: transactions.count - 1, approvalTotal: approvalTotal, openTotal: state.openSellTotal,
                                   twin: cowPlan != nil || existingCoWUID != nil, addedTwin: existingCoWUID != nil,
                                   firstNonce: firstNonce, feeQuotes: feeQuotes)
        let plan = SigningPlan(walletID: walletID, chain: chain, review: review, transactions: transactions, createdAt: now)
        return OneInchLimitOrderPlan(signingPlan: plan, order: order, orderHash: message.digest, cowUID: cowPlan?.uid ?? existingCoWUID,
                                     feeQuotes: feeQuotes)
    }

    /// A taxa da rede de um plano, somada sobre todas as transacoes dele (cada uma com a sua taxa): a estimada e a maxima, os
    /// mesmos rotulos da ordem da CoW. Sem transacao, nada.
    static func networkFeeLines(_ quotes: [EVMFeeQuote], chain: Chain) -> [PlanReview.Line] {
        guard !quotes.isEmpty else { return [] }
        let native = TradeAsset.native(chain)
        let expected = quotes.reduce(BigUInt()) { $0 + $1.expectedCost }
        let maximum = quotes.reduce(BigUInt()) { $0 + $1.maxCost }
        return [.init(networkFeeExpectedLabel, TradeText.amount(expected, native), role: .networkFee(expected)),
                .init(networkFeeMaximumLabel, TradeText.amount(maximum, native), role: .networkFee(maximum))]
    }

    static var networkFeeExpectedLabel: String { kitText("Taxa da rede (estimada)") }
    static var networkFeeMaximumLabel: String { kitText("Taxa da rede (máxima)") }

    /// O texto da revisao da ordem nas duas e do aceite (`PlanReview.acknowledgement`), iguais no iOS e no Android. Sem
    /// promessa de aviso: sem servidor, o app nao garante avisar quando uma executa (pedido do dono, 10/12/2026).
    public static func dualWhereText() -> String {
        kitText("A ordem vai para a CoW e para a 1inch, como duas ordens separadas. As duas podem executar: nesse caso você vende o dobro desta quantidade ao preço limite ou melhor. Se uma executar, a outra continua valendo até o prazo ou até você cancelar.")
    }

    public static func dualAcknowledgementText(double: String) -> String {
        kitText("Entendo que as duas ordens podem executar e que, nesse caso, vendo \(double) ao preço limite ou melhor.")
    }

    /// A revisao das duas juntas: o que pode acontecer dito primeiro, com o aceite obrigatorio, e depois as linhas de cada
    /// livro, sob o nome dele. A venda aparece uma vez (`outgoing`), a de uma ordem; o pior caso, o dobro, esta no aceite e em
    /// `worstCaseOutgoing` (o valor que a camada de voz mede).
    static func dualReview(intent: CoWLimitOrderIntent, cow: PlanReview, oneInch: PlanReview, transactionCount: Int,
                           backgroundWatch: Bool = true, feeQuotes: [EVMFeeQuote] = []) -> PlanReview {
        let double = TradeText.amount(intent.sellAmount * BigUInt(2), intent.sell)
        var lines: [PlanReview.Line] = [
            .init(kitText("Onde"), dualWhereText()),
            .init(kitText("Se as duas executarem"), kitText("Você vende \(double) no total, cada metade ao preço limite ou melhor. Cada livro só tira até a autorização dele e até o saldo da carteira.")),
        ]
        // O dono decide se cancela a outra. A linha e a mesma com ou sem a checagem de segundo plano (`backgroundWatch` nao
        // escolhe mais texto): a checagem as vezes avisa, mas sem servidor nao e garantida, entao a revisao nao promete aviso
        // (pedido do dono, 10/12/2026). Quem mostra qual ainda vale e a lista de ordens.
        lines.append(.init(kitText("Se uma executar"), kitText("A outra continua valendo até o prazo ou até você cancelar. A lista de ordens mostra qual ainda vale.")))
        lines.append(.init(kitText("Cancelar a outra"), kitText("A da CoW, pela lista de ordens. A da 1inch, só na rede, pagando a taxa da rede, mostrada antes de assinar.")))
        // A taxa da rede uma vez so, somada sobre todas as transacoes do plano (as autorizacoes dos dois livros e o embrulho),
        // e nao a de cada lado: a soma e o que sai da carteira (revisao de seguranca de 07/12/2026).
        let feeLabels: Set<String> = [networkFeeExpectedLabel, networkFeeMaximumLabel]
        lines += cow.lines.filter { !feeLabels.contains($0.label) }
            .map { PlanReview.Line(kitText("CoW: \($0.label)"), $0.value, verbatim: $0.verbatim, role: $0.role) }
        lines += oneInch.lines.filter { !feeLabels.contains($0.label) }
            .map { PlanReview.Line(kitText("1inch: \($0.label)"), $0.value, verbatim: $0.verbatim, role: $0.role) }
        lines += networkFeeLines(feeQuotes, chain: intent.chain)
        return PlanReview(
            kind: .limitOrder,
            title: kitText("Ordem limite na CoW e na 1inch: vender \(TradeText.amount(intent.sellAmount, intent.sell)) por \(intent.buy.symbol)"),
            lines: lines, warnings: cow.warnings + oneInch.warnings, transactionCount: transactionCount,
            outgoing: cow.outgoing, incomingMinimum: cow.incomingMinimum, beneficiary: cow.beneficiary,
            acknowledgement: dualAcknowledgementText(double: double),
            worstCaseOutgoing: cow.outgoing.map { PlanReview.Movement(assetID: $0.assetID, amount: $0.amount * BigUInt(2)) }
        )
    }

    static func oneInchReview(intent: CoWLimitOrderIntent, order: OneInchOrder, owner: EVMAddress, fee: OneInchFeeTerms, sellToken: EVMToken,
                              approves: Int, approvalTotal: BigUInt, openTotal: BigUInt, twin: Bool, addedTwin: Bool = false,
                              firstNonce: UInt64, feeQuotes: [EVMFeeQuote] = []) -> PlanReview {
        let expiry = NumberStyle.current.utcStamp(Date(timeIntervalSince1970: TimeInterval(OneInchProtocol.expiration(ofTraits: order.makerTraits))))
        var lines: [PlanReview.Line] = [
            .init(kitText("Rede"), intent.chain.name),
            .init(kitText("Vende"), TradeText.amount(order.makingAmount, intent.sell)),
            .init(kitText("Recebe, no mínimo"), TradeText.amount(order.takingAmount, intent.buy)),
            .init(kitText("Válida até"), expiry, role: .expiry),
            .init(kitText("Execução"), kitText("Só inteira, de uma vez")),
            .init(kitText("Taxa da 1inch"), kitText("\(TradeText.percent(bps: fee.feeBps)), paga por quem executa a ordem, por cima do seu preço. Você recebe no mínimo o valor acima, inteiro, e a ordem só executa quando o mercado cobrir o seu preço mais a taxa")),
            .init(kitText("Destinatário"), owner.checksummed, verbatim: true),
            // A compra passa pela FeeTaker, que a repassa ao destinatario no mesmo preenchimento (ou tudo volta).
            .init(kitText("Passa pelo contrato de taxa da 1inch"), OneInchProtocol.feeTaker.checksummed, verbatim: true, role: .assetReference),
            .init(kitText("Contrato da 1inch"), OneInchProtocol.router.checksummed, verbatim: true, role: .assetReference),
        ]
        if twin {
            lines.append(.init(kitText("Junto com a CoW"), kitText("A mesma venda está também na CoW, numa ordem separada. As duas podem executar.")))
        }
        if approves > 0 {
            lines.append(.init(kitText("Autorização"), kitText("Exata: \(EVMText.amount(approvalTotal, decimals: Int(sellToken.decimals), symbol: sellToken.symbol)), nunca ilimitada")))
            lines.append(.init(kitText("Autorizado a gastar"), OneInchProtocol.router.checksummed, verbatim: true))
        }
        if !openTotal.isZero {
            lines.append(.init(kitText("Outras ordens na 1inch"), kitText("Já há ordens abertas na 1inch vendendo \(EVMText.amount(openTotal, decimals: Int(sellToken.decimals), symbol: sellToken.symbol)). A autorização cobre exatamente a soma com esta, e as ordens juntas nunca tiram mais que isso da carteira.")))
        }
        // A autorizacao e uma transacao na rede: a taxa dela antes de assinar (revisao de seguranca de 07/12/2026). A ordem em
        // si e so uma assinatura, sem taxa.
        lines += networkFeeLines(feeQuotes, chain: intent.chain)
        lines.append(.init(kitText("Cancelar"), kitText("Só na rede, pagando taxa de rede: a 1inch não tem cancelamento grátis garantido")))
        let review = PlanReview(
            kind: .limitOrder, title: kitText("Ordem limite na 1inch: vender \(TradeText.amount(order.makingAmount, intent.sell)) por \(intent.buy.symbol)"),
            lines: lines, transactionCount: approves + 1,
            outgoing: intent.sell.movement(order.makingAmount), incomingMinimum: intent.buy.movement(order.takingAmount),
            beneficiary: owner.checksummed
        )
        return addedTwin ? addedTwinReview(review, intent: intent) : review
    }

    /// A revisao da gemea criada depois (pedido do dono, 14/12/2026): a ordem nova e uma so, mas a mesma venda ja esta aberta
    /// no outro livro, e as duas podem executar. O mesmo aceite obrigatorio e o mesmo pior caso (o dobro) da ordem nas duas,
    /// e as linhas do que acontece se uma executar.
    static func addedTwinReview(_ review: PlanReview, intent: CoWLimitOrderIntent) -> PlanReview {
        let double = TradeText.amount(intent.sellAmount * BigUInt(2), intent.sell)
        let lines = review.lines + [
            .init(kitText("Se uma executar"), kitText("A outra continua valendo até o prazo ou até você cancelar. A lista de ordens mostra qual ainda vale.")),
            .init(kitText("Cancelar a outra"), kitText("A da CoW, pela lista de ordens. A da 1inch, só na rede, pagando a taxa da rede, mostrada antes de assinar.")),
        ]
        return PlanReview(
            kind: review.kind, title: review.title, lines: lines, warnings: review.warnings, transactionCount: review.transactionCount,
            recipient: review.recipient, recipientTag: review.recipientTag, outgoing: review.outgoing,
            incomingMinimum: review.incomingMinimum, beneficiary: review.beneficiary,
            acknowledgement: dualAcknowledgementText(double: double),
            worstCaseOutgoing: review.outgoing.map { PlanReview.Movement(assetID: $0.assetID, amount: $0.amount * BigUInt(2)) }
        )
    }

    /// A linha da revisao da ordem da CoW criada depois para uma ordem que ja esta na 1inch (o par de "Junto com a CoW").
    static var alsoOnOneInchLine: PlanReview.Line {
        .init(kitText("Junto com a 1inch"), kitText("A mesma venda está também na 1inch, numa ordem separada. As duas podem executar."))
    }
}

// MARK: Cancelar e renovar na 1inch

extension DualLimitPlanner {
    /// O cancelamento da 1inch montado sem a base da prova.
    public static let cancelUnprovenNote = kitText("Sem a conferência de que a ordem não executou antes. Depois deste cancelamento, renovar fica indisponível para ela.")

    /// Cancela na rede, numa transacao so, ate 64 ordens da 1inch do dono (`cancelOrders`, bits 0
    /// e 1 de cada faixa). A 1inch nao tem cancelamento gratis garantido: e sempre na rede.
    /// Serve ao "Cancelar" e ao "Renovar todas" (cancela as antigas; as novas sao planejadas
    /// depois, com faixas novas). `state.gasEstimate` e o desta chamada.
    public static func planOneInchCancellation(
        walletID: UUID, account: EVMAccount, chain: Chain, orders: [(order: OneInchOrder, hash: [UInt8])],
        twinOrders: [(traits: BigUInt, hash: [UInt8])] = [],
        state: EVMNetworkState, speed: EVMFeeSpeed = .normal, now: Date = .now, unproven: Bool = false
    ) throws -> SigningPlan {
        // `deployed`, nao `supports`: cancelar uma ordem ja assinada nunca depende do interruptor de lancamento.
        guard OneInchProtocol.deployed(chain) else { throw DualLimitRefusal.unsupportedChain }
        guard state.chain.id == chain.id else { throw DualLimitRefusal.plan(.chainMismatch) }
        let total = orders.count + twinOrders.count
        guard total > 0, total <= OneInchNonces.maxPerCancellation else { throw DualLimitRefusal.oneInch(.invalidTraits) }
        let owner = account.address
        // So ordens da Escalibur, do dono, com o hash certo, na forma nova (FeeTaker) conferida inteira.
        for entry in orders {
            guard entry.order.chain.id == chain.id, entry.order.maker == owner, (try? entry.order.orderHash()) == entry.hash else {
                throw DualLimitRefusal.oneInch(.receiverNotOwner)
            }
            do { try entry.order.checkSolo(owner: owner) } catch let error as OneInchError { throw DualLimitRefusal.oneInch(error) }
        }
        // A gemea sem a ordem inteira (sem registro local nem lista): so os traits da forma da Escalibur (prazo e faixa, nada
        // mais), refeitos do registro das gemeas. O contrato cancela pelo nonce dos traits; o hash vai so no evento.
        for entry in twinOrders {
            let expiration = OneInchProtocol.expiration(ofTraits: entry.traits)
            let nonce = OneInchProtocol.nonce(ofTraits: entry.traits)
            guard entry.hash.count == 32, expiration > 0, OneInchNonces.slotRange.contains(OneInchNonces.slot(ofNonce: nonce)),
                  (try? OneInchProtocol.makerTraits(expiration: expiration, nonce: nonce)) == entry.traits
            else { throw DualLimitRefusal.oneInch(.unexpectedTraits) }
        }
        let pairs = orders.map { (traits: $0.order.makerTraits, hash: $0.hash) } + twinOrders
        let data: [UInt8]
        do { data = try OneInchNonces.cancelCall(orders: pairs) } catch let error as OneInchError { throw DualLimitRefusal.oneInch(error) }
        let expected = pairs
        let rule = EVMContractCallRule(contract: OneInchProtocol.router, function: OneInchNonces.cancelOrdersFunction) { arguments, value in
            guard value.isZero, arguments.count == 2, let traits = arguments[0].arrayValue, let hashes = arguments[1].arrayValue,
                  traits.count == expected.count * 2, hashes.count == traits.count
            else { throw EVMCallRefusal.ruleRejected("cancelOrders") }
            for (index, entry) in expected.enumerated() {
                let slot = OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: entry.traits))
                guard traits[2 * index].uintValue == entry.traits, traits[2 * index + 1].uintValue == OneInchNonces.markerTraits(slot: slot),
                      hashes[2 * index].bytesValue == entry.hash, hashes[2 * index + 1].bytesValue == entry.hash
                else { throw EVMCallRefusal.ruleRejected("cancelOrders") }
            }
        }
        do {
            let quote = try EVMFeeCalculator.quote(chain: chain, state: state, speed: speed, format: .eip1559, plainTransfer: false)
            let nonce = try EVMFeeCalculator.nonce(state)
            guard state.nativeBalance >= quote.maxCost else {
                throw EVMPlanError.insufficientNativeBalance(needed: quote.maxCost, available: state.nativeBalance)
            }
            let transaction = try EVMTransaction(
                chain: chain, account: account, nonce: nonce, fee: quote.fee, gasLimit: quote.gasLimit,
                to: OneInchProtocol.router, value: 0, data: data
            )
            do {
                _ = try EVMCallGuard.inspect(EVMCallProposal(transaction), policy: EVMCallPolicy(contractRules: [rule]))
            } catch let refusal as EVMCallRefusal {
                throw EVMPlanError.refused(refusal)
            }
            let review = PlanReview(
                kind: .cancelOrder,
                title: total == 1 ? kitText("Cancelar ordem limite na 1inch") : kitText("Cancelar \(total) ordens limite na 1inch"),
                lines: [
                    .init(kitText("Rede"), chain.name),
                    .init(kitText("Como"), kitText("cancelOrders no contrato da 1inch, numa transação só")),
                    .init(kitText("Garantia"), kitText("Garantido depois que a transação confirmar: o contrato não aceita mais estas ordens")),
                    .init(kitText("Contrato"), OneInchProtocol.router.checksummed, verbatim: true, role: .assetReference),
                ] + EVMPlanner.feeLines(chain: chain, quote: quote, count: 1) + [.init(kitText("Nonce"), "\(nonce)")]
                    // A base da prova nao foi lida (a rede nao respondeu): o cancelamento sai do mesmo jeito, e a revisao diz
                    // o que deixa de valer depois dele (pentest final de 07/12/2026).
                    + (unproven ? [.init(kitText("Conferência"), DualLimitPlanner.cancelUnprovenNote)] : []),
                transactionCount: 1
            )
            return SigningPlan(walletID: walletID, chain: chain, review: review, transactions: [transaction], createdAt: now)
        } catch let error as EVMPlanError {
            throw DualLimitRefusal.plan(error)
        } catch is EVMTransactionError {
            throw DualLimitRefusal.plan(.gasLimitAboveCap)
        }
    }
}
