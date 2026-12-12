import EscaliburChains
import EscaliburCore
import Foundation

/// Varias assinaturas num pedido so (decisao do dono, 27/11/2026): a troca com a autorizacao antes, e "Assinar tudo na
/// Cold" das ordens limite da lista "Para assinar", com a autorizacao exata da soma quando falta. Um toque de entrega, uma
/// revisao no aparelho (a passphrase digitada uma vez), e a volta numa sequencia de QR numerados que o app le inteira: so
/// com TODAS as assinaturas conferidas alguma coisa vai para a rede ou para a CoW (tudo ou nada).
///
/// O formato e o do desenho do firmware (revisoes/ordem-limite-cold/lote.md, 27/11/2026): pacote v2 do tipo 03. O app so
/// manda o lote ao aparelho que o anuncia (`supported(by:)`, do `Features.escalibur_batch`); sem o anuncio, um pedido v1 por
/// transacao, em sequencia (`ColdSignModel`), com a mesma regra de tudo ou nada. A ordem da 1inch (registro 13) so vai ao
/// aparelho que a monta com a FeeTaker (`signsOneInch`, 2.13.1.6 ou mais novo).
public enum ColdBatch {
    /// Sem uso no envio (quem decide e o anuncio do aparelho, `supported(by:)`); fica para os testes antigos.
    public static let available = false

    public static let version: UInt8 = 2
    public static let kind: UInt8 = 3
    /// O teto do lote (lote.md 1): 64 ordens e 8 transacoes.
    public static let maximumOrders = 64
    public static let maximumTransactions = 8
    /// O conteudo de um registro (lote.md 1): o registro 11 leva o pedido v1 inteiro da transacao, ate 8.192 bytes.
    public static let maximumRecord = 8_192

    /// O pedido v1 da transacao cabe num registro 11. A calldata que cabe e um pouco menos que 8.192 bytes: o pedido leva o
    /// cabecalho, a abertura com os primeiros 1.024 bytes e um registro por pedaco de 1.024 (`maximumBatchCalldata` mede).
    /// A que nao cabe vai como pedido avulso, nao derruba o lote.
    public static func fitsInRecord(_ tx: EVMTransaction, wallet: ColdOrder.Wallet = .standard) -> Bool {
        guard var order = try? ColdEVMOrder.build(tx, display: ColdOrderDisplay(amount: tx.value, assetID: tx.chain.id,
                                                                                 destination: tx.to.checksummed, fee: tx.maxExecutionCost),
                                                  maximumData: ColdEVMOrder.maximumData)
        else { return false }
        order.wallet = wallet
        return ((try? ColdOrderWire.package(order))?.count ?? Int.max) <= maximumRecord
    }
    /// A Order compacta (registro 12): os 12 campos de GPv2Order.Data em binario fixo.
    public static let compactOrderSize = 197
    static let resultMagic: [UInt8] = Array("ESCL".utf8)

    /// Por que o lote nao foi montado ou nao foi aceito na volta.
    public enum Refusal: Error, Equatable, Sendable {
        case empty
        case tooMany
        /// Transacao de outra rede ou conta, fora de sequencia de nonce, ou que nao e EVM.
        case transactionOutOfShape
        /// Uma ordem fora do padrao do lote (vai sozinha pelo pedido v1, com a tela de uma ordem so).
        case orderNotBatchable(Int)
        /// Uma transacao que o aparelho derrubaria no lote: approve sem limite, a quem o aparelho nao conhece, ou de zero;
        /// embrulho sem valor; chamada que nao e das revisoes do lote. Vai sozinha.
        case transactionNotBatchable(Int)
        /// Duas ordens iguais (os 197 B identicos): teriam o mesmo UID na CoW, e o aparelho recusa.
        case duplicateOrders
        /// Uma ordem da 1inch que o aparelho nao montaria igual (forma fora da Escalibur).
        case oneInchNotBatchable(Int)
        /// A volta nao e deste lote, nao tem todas as assinaturas, ou uma delas nao e do dono: nada e enviado.
        case incomplete
        case declined
        case failed
    }

    /// Uma ordem entra no lote so no padrao que o aparelho aceita sem a tela de uma ordem so (lote.md 2, item 4): quem
    /// recebe e o dono, sem taxa, venda, saldo ERC-20 dos dois lados e o appData da Escalibur. Fora disso, ela vai sozinha:
    /// o aparelho derrubaria o lote inteiro. Token fora da lista do aparelho entra (decisao do dono, 27/11/2026): o aparelho
    /// mostra o aviso na pagina da ordem e o deslizar de risco no fim, e nunca recusa por isso.
    public static func batchable(_ order: CoWOrder, owner: EVMAddress) -> Bool {
        order.receiver == owner && order.feeAmount.isZero && order.kind == "sell" && order.sellTokenBalance == "erc20"
            && order.buyTokenBalance == "erc20" && order.appData == CoWAppData.limitOrder.hash
    }

    /// Os tokens que o aparelho conhece alem da lista da base, por rede: a copia do `escalibur_tokens.py` do firmware
    /// (os embrulhados e as stablecoins das redes de troca, tirados do TokenRegistry do app). Token fora daqui entra no lote
    /// com o aviso do aparelho; a lista ainda serve para as casas do "sem limite" do approve.
    public static let deviceTokens: [UInt64: [String: Int]] = {
        // (rede, endereco em minusculas, casas), na ordem do `EXTRA_TOKENS` do firmware (firmware-limite, 27/11/2026).
        let list: [(UInt64, String, Int)] = [
            (1, "c02aaa39b223fe8d0a0e5c4f27ead9083c756cc2", 18),
            (1, "a0b86991c6218b36c1d19d4a2e9eb0ce3606eb48", 6),
            (1, "dac17f958d2ee523a2206206994597c13d831ec7", 6),
            (1, "6b175474e89094c44da98b954eedeac495271d0f", 18),
            (1, "2260fac5e5542a773aa44fbcfedf7c193bc2c599", 8),
            (42161, "82af49447d8a07e3bd95bd0d56f35241523fbab1", 18),
            (42161, "af88d065e77c8cc2239327c5edb3a432268e5831", 6),
            (42161, "fd086bc7cd5c481dcc9c85ebe478a1c0b69fcbb9", 6),
            (8453, "4200000000000000000000000000000000000006", 18),
            (8453, "833589fcd6edb6e08f4c7c32d4f71b54bda02913", 6),
            (137, "0d500b1d8e8ef31e21c99d1db9a6444d3adf1270", 18),
            (137, "3c499c542cef5e3811e1192ce70d8cc03d5c3359", 6),
            (137, "c2132d05d31c914a87c6611c10748aeb04b58e8f", 6),
            (43114, "b31f66aa3c1e785363f0875a1b74e27b85fd66c7", 18),
            (43114, "b97ef9ef8734c71904d8002f8b6bc66dd9c48a6e", 6),
            (43114, "9702230a8ea53601f5cd2dc00fdbc13d4df4a8c7", 6),
            (56, "bb4cdb9cbd36b01bd1cbaebf2de08d9173bc095c", 18),
            (56, "55d398326f99059ff775485246999027b3197955", 18),
            (56, "8ac76a51cc950d9822d68b83fe1ad97b32cd580d", 18),
            (9745, "6100e367285b01f48d07953803a2d8dca5d19873", 18),
            (9745, "b8ce59fc3717ada4c02eadf9682a9e934f625ebb", 6),
            (9745, "2d661c89d812261039af9764eceaaee884f5f67f", 6),
            (59144, "e5d7c2a44ffddf6b295a15c148167daaaf5cf34f", 18),
            (59144, "176211869ca2b568f2a7d4ee941e073a821ee1ff", 6)
        ]
        return list.reduce(into: [:]) { $0[$1.0, default: [:]][$1.1] = $1.2 }
    }()

    /// O token esta na lista do aparelho nesta rede.
    public static func deviceKnows(_ token: EVMAddress, chainID: UInt64) -> Bool {
        // A moeda da rede (o 0xEeee que a CoW usa para comprar o nativo): o aparelho conhece nas redes da CoW.
        if token == CoWProtocol.buyNativeToken { return Chain.all.contains { $0.evmChainID == chainID && CoWProtocol.supports($0) } }
        return deviceTokens[chainID]?[Hex.encode(token.bytes)] != nil
    }

    /// Quem pode receber o approve dentro do lote (`escalibur_spenders.py` do firmware, as fontes da fria): o VaultRelayer
    /// da CoW, os routers da PancakeSwap e da ShibaSwap da rede, o da 1inch, e as pontes (o TokenMessengerV2 do CCTP, o SpokePool do
    /// Across e o UsdtOFT da Legacy Mesh, formato-ponte.md).
    public static func batchSpenders(_ chain: Chain) -> Set<EVMAddress> {
        var out: Set<EVMAddress> = CoWProtocol.supports(chain) ? [CoWProtocol.vaultRelayer] : []
        if let pancake = PancakeDeployment.on(chain) { out.insert(pancake.router) }
        if let shiba = ShibaSwapDeployment.on(chain) { out.insert(shiba.router) }
        // O roteador da 1inch, nas redes dela (firmware escalibur-1inch, "1inch (Aggregation Router V6)").
        // `supports`, de proposito, e nao `deployed` (conferido na revisao final de 08/12/2026, B2): esta lista so autoriza o
        // approve NOVO e com valor dentro do lote (`batchable` recusa o valor zero), nunca a retirada. Com o interruptor da
        // 1inch desligado, nenhuma autorizacao nova ao router dela pode sair (`OneInchSwitchTests`). Quem mostra a autorizacao
        // que ja existe, para retirar, e `TradeAllowanceSpenders.known`, que usa `deployed`.
        if OneInchProtocol.supports(chain) { out.insert(OneInchProtocol.router) }
        return out.union(bridgeContracts(chain))
    }

    /// Os contratos das pontes nesta rede, que o aparelho revisa no lote com a pagina da ponte.
    static func bridgeContracts(_ chain: Chain) -> Set<EVMAddress> {
        var out: Set<EVMAddress> = []
        if let bridge = BridgeAllowlist.chain(chain) {
            if bridge.cctp != nil { out.insert(BridgeAllowlist.tokenMessenger) }
            if let across = bridge.across { out.insert(across.spokePool) }
        }
        if let mesh = USDT0Mesh.source(chain) { out.insert(mesh.oft) }
        return out
    }

    /// O deposito de uma ponte, como o app monta (`CCTPCalldata`, `AcrossCalldata`, `USDT0Mesh`): o seletor dela no
    /// contrato dela. O aparelho confere o resto (quem recebe, taxas, e na Mesh a conta Tron da carteira).
    static func isBridgeDeposit(_ tx: EVMTransaction, chain: Chain) -> Bool {
        let selector = Array(tx.data.prefix(4))
        if let bridge = BridgeAllowlist.chain(chain) {
            if bridge.cctp != nil, tx.to == BridgeAllowlist.tokenMessenger, selector == CCTPCalldata.depositForBurnWithHook.selector { return true }
            if let across = bridge.across, tx.to == across.spokePool, selector == AcrossCalldata.deposit.selector { return true }
        }
        if let mesh = USDT0Mesh.source(chain), tx.to == mesh.oft, selector == USDT0Mesh.sendFunction.selector { return true }
        return false
    }

    /// O "sem limite" do aparelho (`risk.is_unlimited`): a partir de 2^255, um 2^k - 1 com k >= 63 e k multiplo de 8 (ou um
    /// a menos), ou mais que 10^15 unidades inteiras do token.
    public static func unlimited(_ amount: BigUInt, decimals: Int?) -> Bool {
        if amount >= BigUInt.power(of: 2, 255) { return true }
        let next = amount + 1
        let bits = next.bigEndianBytes.drop { $0 == 0 }
        if let first = bits.first, first.nonzeroBitCount == 1, bits.dropFirst().allSatisfy({ $0 == 0 }) {
            let k = (bits.count - 1) * 8 + (7 - first.leadingZeroBitCount)
            if k >= 63, k % 8 == 0 || k % 8 == 7 { return true }
        }
        if let decimals, amount > BigUInt.power(of: 10, 15 + decimals) { return true }
        return false
    }

    /// Uma transacao entra no lote so numa das formas que o aparelho revisa nele (`lote.transacao` do firmware): o approve
    /// exato e com limite a um spender conhecido (de token da lista ou nao, com o aviso do aparelho); o embrulho do nativo com
    /// valor; a troca pela PancakeSwap ou pela ShibaSwap da rede.
    public static func batchable(_ tx: EVMTransaction, chain: Chain) -> Bool {
        guard let chainID = chain.evmChainID else { return false }
        let data = tx.data
        if data.count == 68, Array(data.prefix(4)) == [0x09, 0x5E, 0xA7, 0xB3] {
            guard tx.value.isZero, Array(data[4..<16]).allSatisfy({ $0 == 0 }), let spender = EVMAddress(bytes: Array(data[16..<36])),
                  batchSpenders(chain).contains(spender)
            else { return false }
            let amount = BigUInt(bigEndian: Array(data[36..<68]))
            return !amount.isZero && !unlimited(amount, decimals: deviceTokens[chainID]?[Hex.encode(tx.to.bytes)])
        }
        if data == [0xD0, 0xE3, 0x0D, 0xB0] {
            return !tx.value.isZero && CoWProtocol.wrappedNative(on: chain)?.contract == tx.to
        }
        if isBridgeDeposit(tx, chain: chain) { return fitsInRecord(tx) }
        let routers = [PancakeDeployment.on(chain)?.router, ShibaSwapDeployment.on(chain)?.router].compactMap { $0 }
        return routers.contains(tx.to) && TradeRouterDeadline.read(data) != nil && fitsInRecord(tx)
    }

    /// A Order compacta: sellToken, buyToken, receiver (20 cada), sellAmount e buyAmount (32), validTo (4), appData (32),
    /// feeAmount (32), kind (00 venda), partiallyFillable (1), saldos (00 = erc20/erc20) e 2 bytes reservados em zero.
    public static func compact(_ order: CoWOrder) throws -> [UInt8] {
        guard order.kind == "sell", order.sellTokenBalance == "erc20", order.buyTokenBalance == "erc20" else {
            throw Refusal.orderNotBatchable(0)
        }
        func word(_ value: BigUInt) throws -> [UInt8] {
            let bytes = value.bigEndianBytes.drop { $0 == 0 }
            guard bytes.count <= 32 else { throw Refusal.orderNotBatchable(0) }
            return [UInt8](repeating: 0, count: 32 - bytes.count) + bytes
        }
        var out = order.sellToken.bytes + order.buyToken.bytes + order.receiver.bytes
        out += try word(order.sellAmount) + word(order.buyAmount) + order.validTo.bigEndianByteArray
        guard order.appData.count == 32 else { throw Refusal.orderNotBatchable(0) }
        out += order.appData + (try word(order.feeAmount))
        out += [0x00, order.partiallyFillable ? 1 : 0, 0x00, 0x00, 0x00]
        return out
    }

    /// O aparelho le o lote v2: so quando ele anuncia (`ColdAccounts.batchVersion`, do `Features.escalibur_batch`) a mesma
    /// versao deste formato. Firmware antigo, ou sem o anuncio: uma a uma, pelo pedido v1.
    public static func supported(by batchVersion: UInt32?) -> Bool {
        batchVersion == UInt32(version)
    }

    /// A base e o primeiro build do firmware que montam a ordem da 1inch com a FeeTaker a partir do registro 13 com os termos
    /// da taxa (2.13.1.6, `oneinch_order.py` e `lote._confere_1inch`; os vetores do teste dele batem com os daqui,
    /// `ColdOneInchFirmwareVectorTests`). Antes dele, o aparelho so conhecia o registro de 116 bytes, sem a taxa, que o livro
    /// recusa.
    public static let oneInchBase = "2.13.1"
    public static let oneInchFirstBuild: UInt32 = 6

    /// O aparelho assina a ordem da 1inch (so nela ou nas duas) pelo lote: a base 2.13.1 com o build 6 ou mais, como a ultima
    /// busca das contas informou, e o lote v2 anunciado (o registro 13 so anda no lote). A mesma comparacao da tela da foto
    /// (`ColdPictureScreen.forFirmware`): a base exata e o build como numero. Versao mais antiga, ausente ou de outra base: so
    /// a CoW, como antes.
    public static func signsOneInch(base: String?, build: UInt32?, batchVersion: UInt32?) -> Bool {
        guard supported(by: batchVersion), base == oneInchBase, let build else { return false }
        return build >= oneInchFirstBuild
    }

    /// O que vai num lote: as transacoes EVM em ordem de nonce (a autorizacao, o embrulho, a troca), depois as ordens. Todas
    /// da mesma rede, da mesma conta e da mesma carteira do aparelho.
    public struct Plan: Sendable {
        public let chain: Chain
        public let account: EVMAccount
        public let wallet: ColdOrder.Wallet
        public let transactions: [EVMTransaction]
        public let orders: [(order: CoWOrder, message: EIP712ValidatedMessage)]
        /// As ordens da 1inch (registro 13, firmware escalibur-1inch): cada uma com o indice da gemea em `orders` (a mesma
        /// venda na CoW, numa ordem independente: so para o aparelho mostrar o aviso de vender o dobro), ou nil (so 1inch).
        public let oneInch: [(order: OneInchOrder, message: EIP712ValidatedMessage, sibling: Int?)]

        public init(chain: Chain, account: EVMAccount, wallet: ColdOrder.Wallet, transactions: [EVMTransaction],
                    orders: [(order: CoWOrder, message: EIP712ValidatedMessage)],
                    oneInch: [(order: OneInchOrder, message: EIP712ValidatedMessage, sibling: Int?)] = []) {
            self.chain = chain
            self.account = account
            self.wallet = wallet
            self.transactions = transactions
            self.orders = orders
            self.oneInch = oneInch
        }

        public var count: Int { transactions.count + orders.count + oneInch.count }

        /// O lote de um plano ja montado (as ordens da lista juntas, `SigningPlan.limitOrderBatch`): as transacoes na ordem
        /// do plano (a de nonce), depois as ordens. nil se o plano tem outra coisa, ou uma ordem fora da Order padrao.
        /// `oneInchOrders`: as ordens da 1inch do plano (`OneInchLimitOrderPlan.order`), de onde sai so o que a mensagem
        /// tipada nao leva e o registro 13 tem de levar: os termos da taxa da extensao FeeTaker. Sem elas, um plano com
        /// ordem da 1inch nao vira lote (nil): o aparelho nao teria como montar a mesma extensao.
        public init?(_ plan: SigningPlan, account: EVMAccount, wallet: ColdOrder.Wallet, oneInchOrders: [OneInchOrder] = []) {
            var transactions: [EVMTransaction] = []
            var orders: [(order: CoWOrder, message: EIP712ValidatedMessage)] = []
            var oneInchMessages: [EIP712ValidatedMessage] = []
            for transaction in plan.transactions {
                switch transaction {
                case let tx as EVMTransaction: transactions.append(tx)
                case let message as EIP712ValidatedMessage:
                    if let order = CoWOrder(validated: message) { orders.append((order, message)) }
                    else if message.typedData.domain["verifyingContract"].flatMap(ColdBatch.address) == OneInchProtocol.router {
                        oneInchMessages.append(message)
                    } else { return nil }
                default: return nil
                }
            }
            // Cada ordem da 1inch refeita como o aparelho a monta, e so aceita se o digesto for o do plano. A gemea na CoW e
            // achada pelos valores (mesmos tokens, quantidade, minimo e prazo): nada na ordem assinada aponta para ela.
            var oneInch: [(order: OneInchOrder, message: EIP712ValidatedMessage, sibling: Int?)] = []
            for message in oneInchMessages {
                guard let planned = oneInchOrders.first(where: { (try? $0.orderHash()).map { Hash.constantTimeEqual($0, message.digest) } == true }),
                      let fee = planned.fee,
                      let found = ColdBatch.rebuild(message, owner: account.address, fee: fee, siblings: orders.map(\.order))
                else { return nil }
                oneInch.append((found.order, message, found.sibling))
            }
            self.init(chain: plan.chain, account: account, wallet: wallet, transactions: transactions, orders: orders, oneInch: oneInch)
        }
    }

    /// As assinaturas do lote (transacoes, depois as ordens da CoW, depois as da 1inch) de volta na ordem do plano que as juntou.
    public static func inPlanOrder(_ signed: [SignedTransaction], plan: SigningPlan) throws -> [SignedTransaction] {
        let transactions = plan.transactions.filter { $0 is EVMTransaction }.count
        guard signed.count == plan.transactions.count, transactions <= signed.count else { throw Refusal.incomplete }
        let messages = plan.transactions.compactMap { $0 as? EIP712ValidatedMessage }
        let cow = messages.filter { CoWOrder(validated: $0) != nil }
        let batchOrder = cow + messages.filter { CoWOrder(validated: $0) == nil }
        var tx = 0
        return try plan.transactions.map { item in
            if item is EVMTransaction {
                defer { tx += 1 }
                return signed[tx]
            }
            guard let message = item as? EIP712ValidatedMessage,
                  let index = batchOrder.firstIndex(where: { Hash.constantTimeEqual($0.digest, message.digest) })
            else { throw Refusal.incomplete }
            return signed[transactions + index]
        }
    }

    /// O plano so vai pelo lote: tem uma ordem da 1inch (mensagem do dominio do router dela), que o aparelho monta inteira
    /// sozinho (registro 13). A ordem e o cancelamento fora da cadeia da CoW (`OrderCancellations`) nao pedem lote: vao um a
    /// um, pelo pedido de sempre (pentest final, 07/12/2026: o cancelamento caia no lote e parava em "Atualize a Escalibur
    /// Cold para assinar ordens na 1inch").
    public static func isRequired(for plan: SigningPlan) -> Bool {
        plan.transactions.contains { item in
            guard let message = item as? EIP712ValidatedMessage else { return false }
            return message.typedData.domain["verifyingContract"].flatMap(ColdBatch.address) == OneInchProtocol.router
        }
    }

    static func address(_ value: EIP712Value) -> EVMAddress? {
        switch value {
        case .string(let text): return try? EVMAddress(text)
        default: return nil
        }
    }

    /// A ordem da 1inch de uma mensagem do plano, refeita so com os campos que o registro 13 leva (os termos da taxa
    /// inclusive) e as constantes compiladas da rede (a FeeTaker e quem recebe a taxa), exatamente como o firmware tem de
    /// fazer: os traits da Escalibur com o prazo e o nonce da mensagem, a extensao FeeTaker sem predicado e o salt da semente
    /// da ordem (`OneInchOrder.soloSeed`), a mesma forma na ordem so da 1inch e na gemea de uma ordem nas duas. `twins`: as
    /// ordens da CoW do lote; a gemea e a de mesmos tokens, quantidade, minimo e prazo (so para mostrar). nil se o digesto
    /// refeito nao for o da mensagem.
    static func rebuild(_ message: EIP712ValidatedMessage, owner: EVMAddress, fee: OneInchFeeTerms,
                        siblings twins: [CoWOrder]) -> (order: OneInchOrder, sibling: Int?)? {
        func text(_ key: String) -> String? {
            switch message.typedData.message[key] {
            case .string(let value)?, .number(let value)?: return value
            default: return nil
            }
        }
        guard let traits = text("makerTraits").flatMap({ BigUInt(decimal: $0) }),
              let making = text("makingAmount").flatMap({ BigUInt(decimal: $0) }),
              let taking = text("takingAmount").flatMap({ BigUInt(decimal: $0) }),
              let makerAsset = text("makerAsset").flatMap({ try? EVMAddress($0) }),
              let takerAsset = text("takerAsset").flatMap({ try? EVMAddress($0) }),
              let salt = text("salt").flatMap({ BigUInt(decimal: $0) }),
              text("receiver").flatMap({ try? EVMAddress($0) }) == OneInchProtocol.feeTaker
        else { return nil }
        let nonce = OneInchProtocol.nonce(ofTraits: traits)
        let expiration = OneInchProtocol.expiration(ofTraits: traits)
        guard let rebuiltTraits = try? OneInchProtocol.makerTraits(expiration: expiration, nonce: nonce), rebuiltTraits == traits,
              let ext = try? OneInchProtocol.feeExtension(chain: message.chain, receiver: owner, terms: fee)
        else { return nil }
        let seed = OneInchOrder.soloSeed(owner: owner, sellToken: makerAsset, buyToken: takerAsset, making: making, taking: taking, traits: traits)
        let order = OneInchOrder(chain: message.chain, salt: OneInchProtocol.salt(extension: ext, seed: seed), maker: owner,
                                 receiver: OneInchProtocol.feeTaker, makerAsset: makerAsset, takerAsset: takerAsset,
                                 makingAmount: making, takingAmount: taking, makerTraits: traits, extensionData: ext)
        guard order.salt == salt, (try? order.checkSolo(owner: owner)) != nil,
              (try? order.orderHash()).map({ Hash.constantTimeEqual($0, message.digest) }) == true
        else { return nil }
        let twin = twins.firstIndex { cow in
            cow.sellToken == makerAsset && cow.buyToken == takerAsset && cow.sellAmount == making && cow.buyAmount == taking
                && UInt64(cow.validTo) == expiration && cow.receiver == owner
        }
        return (order, twin)
    }

    /// O registro 13 (firmware 2.13.1.6, `lote.py` e `oneinch_order.read_record`; conferido byte a byte com os vetores do
    /// teste do firmware em `ColdOneInchFirmwareVectorTests`): makerAsset 20,
    /// takerAsset 20, makingAmount 32, takingAmount 32, expiration 5, faixa 4, gemea 1 (FF so 1inch; senao o numero do item
    /// da CoW com a mesma venda, a partir de 1, contando todos os itens depois do registro 10: so para o aparelho mostrar que
    /// as duas podem executar e o dobro que sairia; nao muda a ordem montada, que nao tem predicado), reservado 2; depois os termos da taxa: taxa do
    /// resolvedor em 1e5 (2), numerador do desconto da whitelist em 1e2 (1), tamanho da whitelist (1, ate 32) e os 10 bytes
    /// de baixo de cada endereco dela. 120 bytes mais 10 por endereco. O aparelho monta o resto sozinho, com a FeeTaker e
    /// quem recebe a taxa compilados por rede e o proprio dono como recebedor final.
    public static func compactOneInch(_ order: OneInchOrder, siblingItem: Int?) throws -> [UInt8] {
        let expiration = OneInchProtocol.expiration(ofTraits: order.makerTraits)
        let slot = OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: order.makerTraits))
        guard expiration > 0, expiration < 1 << 40, OneInchNonces.slotRange.contains(slot), let fee = order.fee,
              let making = order.makingAmount.bigEndianBytes(padTo: 32), let taking = order.takingAmount.bigEndianBytes(padTo: 32)
        else { throw Refusal.oneInchNotBatchable(0) }
        let sibling: UInt8
        if let siblingItem {
            guard (1...254).contains(siblingItem) else { throw Refusal.tooMany }
            sibling = UInt8(siblingItem)
        } else {
            sibling = 0xFF
        }
        let expirationBytes = (0..<5).map { UInt8(truncatingIfNeeded: expiration >> (8 * (4 - $0))) }
        let slotBytes = (0..<4).map { UInt8(truncatingIfNeeded: slot >> (8 * (3 - $0))) }
        let feeBytes = [UInt8(fee.resolverFee >> 8), UInt8(fee.resolverFee & 0xFF), fee.whitelistDiscountNumerator, UInt8(fee.whitelist.count)]
            + fee.whitelist.flatMap { $0 }
        return order.makerAsset.bytes + order.takerAsset.bytes + making + taking + expirationBytes + slotBytes + [sibling, 0, 0] + feeBytes
    }

    /// O pacote v2 do lote: cabecalho `ESCP` versao 02 tipo 03 familia 00, o registro 10 (chainId, caminho, numero de itens),
    /// um registro 11 por transacao (o pacote v1 inteiro dela) e um 12 por ordem (a compacta), e o SHA-256 no fim (o id do
    /// lote, que a volta tem de repetir). Recusa antes de qualquer toque o que o aparelho recusaria.
    public static func package(_ plan: Plan) throws -> [UInt8] {
        guard plan.count > 0 else { throw Refusal.empty }
        guard plan.orders.count + plan.oneInch.count <= maximumOrders, plan.transactions.count <= maximumTransactions else { throw Refusal.tooMany }
        // Cada CoW e gemea de uma 1inch so, e duas da 1inch nunca na mesma faixa (as recusas do firmware).
        let siblings = plan.oneInch.compactMap(\.sibling)
        let slots = plan.oneInch.map { OneInchNonces.slot(ofNonce: OneInchProtocol.nonce(ofTraits: $0.order.makerTraits)) }
        guard Set(siblings).count == siblings.count, Set(slots).count == slots.count else { throw Refusal.duplicateOrders }
        for (index, item) in plan.oneInch.enumerated() {
            guard item.message.account == plan.account, item.message.chain.id == plan.chain.id, OneInchProtocol.supports(plan.chain),
                  item.order.maker == plan.account.address, (try? item.order.checkSolo(owner: plan.account.address)) != nil,
                  (try? item.order.orderHash()).map({ Hash.constantTimeEqual($0, item.message.digest) }) == true
            else { throw Refusal.oneInchNotBatchable(index) }
        }
        guard plan.chain.family == .evm, let chainID = plan.chain.evmChainID else { throw Refusal.transactionOutOfShape }
        let path = plan.account.path.components
        for (index, tx) in plan.transactions.enumerated() {
            guard tx.chain.id == plan.chain.id, tx.account == plan.account,
                  index == 0 || tx.nonce == plan.transactions[index - 1].nonce + 1
            else { throw Refusal.transactionOutOfShape }
        }
        for (index, tx) in plan.transactions.enumerated() where !batchable(tx, chain: plan.chain) {
            throw Refusal.transactionNotBatchable(index)
        }
        let compacts = try plan.orders.map { try compact($0.order) }
        guard Set(compacts).count == compacts.count else { throw Refusal.duplicateOrders }
        for (index, item) in plan.orders.enumerated() {
            guard item.message.account == plan.account, item.message.chain.id == plan.chain.id,
                  Hash.constantTimeEqual(try item.order.digest(), item.message.digest),
                  batchable(item.order, owner: plan.account.address)
            else { throw Refusal.orderNotBatchable(index) }
        }
        func record(_ type: UInt8, _ content: [UInt8]) throws -> [UInt8] {
            guard content.count <= maximumRecord else { throw ColdOrderError.tooLarge(bytes: content.count) }
            return [type, UInt8(content.count >> 16 & 0xFF), UInt8(content.count >> 8 & 0xFF), UInt8(content.count & 0xFF)] + content
        }
        var body = try record(0x10, chainID.bigEndianByteArray + path.flatMap(\.bigEndianByteArray) + UInt16(plan.count).bigEndianByteArray)
        for tx in plan.transactions {
            var order = try ColdEVMOrder.build(tx, display: ColdOrderDisplay(amount: tx.value, assetID: plan.chain.id,
                                                                             destination: tx.to.checksummed, fee: tx.maxExecutionCost),
                                               maximumData: ColdEVMOrder.maximumData)
            order.wallet = plan.wallet
            body += try record(0x11, try ColdOrderWire.package(order))
        }
        for item in plan.orders { body += try record(0x12, try compact(item.order)) }
        for item in plan.oneInch {
            body += try record(0x13, try compactOneInch(item.order, siblingItem: item.sibling.map { plan.transactions.count + $0 + 1 }))
        }
        let records = 1 + plan.count
        let total = 16 + body.count + 32
        guard total <= ColdOrderWire.maximumPackage else { throw ColdOrderError.tooLarge(bytes: total) }
        let header = ColdOrderWire.magic + [version, kind, 0x00, plan.wallet.rawValue] + UInt32(total).bigEndianByteArray
            + UInt16(records).bigEndianByteArray + [0, 0]
        let unhashed = header + body
        return unhashed + Hash.sha256(unhashed)
    }

    /// A volta do lote (`ESCL`, ja decifrada dos QR): magia, versao, situacao, numero de itens (2), o id do lote (32) e, por
    /// item, o tipo (01 transacao, 02 ordem) e 65 bytes (transacao: v como id de recuperacao, r, s; ordem: r, s, v = 27 ou
    /// 28), e o SHA-256 de tudo antes dele. Tudo ou nada: cada assinatura tem de valer para o digesto que o APP calculou do
    /// proprio item e recuperar a chave do dono; o numero de itens, a ordem dos tipos e o id do lote tem de ser os deste
    /// pedido. Faltou uma, ou uma nao confere: nenhuma sai daqui. Devolve as transacoes assinadas e depois as ordens, na
    /// ordem do plano.
    public static func signed(_ bytes: [UInt8], batchID: [UInt8], plan: Plan) throws -> [SignedTransaction] {
        guard bytes.count >= 4 + 4 + 32 + 32, Array(bytes.prefix(4)) == resultMagic, bytes[4] == 1,
              Hash.constantTimeEqual(Hash.sha256(Array(bytes.dropLast(32))), Array(bytes.suffix(32)))
        else { throw Refusal.incomplete }
        switch ColdOrderWire.Situation(rawValue: UInt64(bytes[5])) {
        case .signed?: break
        case .declined?: throw Refusal.declined
        default: throw Refusal.failed
        }
        let count = Int(bytes[6]) << 8 | Int(bytes[7])
        guard count == plan.count, Hash.constantTimeEqual(Array(bytes[8..<40]), batchID),
              bytes.count == 40 + count * 66 + 32
        else { throw Refusal.incomplete }
        var out: [SignedTransaction] = []
        for index in 0..<count {
            let item = Array(bytes[(40 + index * 66)..<(40 + (index + 1) * 66)])
            let isTransaction = index < plan.transactions.count
            let isOneInch = index >= plan.transactions.count + plan.orders.count
            guard item[0] == (isTransaction ? 0x01 : isOneInch ? 0x05 : 0x02) else { throw Refusal.incomplete }
            let signature = Array(item.dropFirst())
            do {
                if isTransaction {
                    let tx = plan.transactions[index]
                    guard signature[0] <= 1, tx.account.address == plan.account.address else { throw Refusal.incomplete }
                    out.append(try tx.assemble(with: [ProducedSignature(bytes: Array(signature[1...]), recoveryID: signature[0])]))
                } else {
                    let message = isOneInch ? plan.oneInch[index - plan.transactions.count - plan.orders.count].message
                        : plan.orders[index - plan.transactions.count].message
                    guard signature[64] == 27 || signature[64] == 28, message.account.address == plan.account.address else { throw Refusal.incomplete }
                    out.append(try message.assemble(with: [ProducedSignature(bytes: Array(signature.prefix(64)), recoveryID: signature[64] - 27)]))
                }
            } catch {
                // A assinatura nao recupera a chave do dono sobre o digesto do app: o lote inteiro e recusado.
                throw Refusal.incomplete
            }
        }
        return out
    }
}

/// A lista "Para assinar" da carteira fria: ordens limite que o dono montou e ainda nao assinou, para assinar todas de uma
/// vez na Cold. So a intencao de cada uma (o par, o valor, o minimo e a validade); o plano, o nonce e a autorizacao sao
/// montados na hora de assinar, como em toda ordem. Nada daqui e assinado nem enviado sozinho.
public struct ColdSigningQueue: Sendable, Codable, Equatable {
    public struct Entry: Sendable, Codable, Equatable, Identifiable {
        public let id: UUID
        public let walletID: UUID
        public let chainID: String
        public let sellAssetID: String
        public let buyAssetID: String
        /// Em unidades do token vendido e do comprado.
        public let amountIn: BigUInt
        public let minimumOut: BigUInt
        /// nil: "ate cancelar".
        public let validFor: TimeInterval?
        public let addedAt: Date
        /// "Refazer quando vencer", como na ordem de uma so: depois de enviada, a ordem entra na renovacao, que so avisa e
        /// deixa a refeita pronta para o dono encostar a Cold (nunca assina sozinha).
        public let renewOnExpiry: Bool
        /// Refazendo uma ordem vencida (`LimitRenewal`): o id dela, que sai da renovacao quando esta for enviada.
        public let replacesRenewal: String?

        public init(id: UUID = UUID(), walletID: UUID, chainID: String, sellAssetID: String, buyAssetID: String, amountIn: BigUInt,
                    minimumOut: BigUInt, validFor: TimeInterval?, addedAt: Date = .now, renewOnExpiry: Bool = false,
                    replacesRenewal: String? = nil) {
            self.renewOnExpiry = renewOnExpiry
            self.replacesRenewal = replacesRenewal
            self.id = id
            self.walletID = walletID
            self.chainID = chainID
            self.sellAssetID = sellAssetID
            self.buyAssetID = buyAssetID
            self.amountIn = amountIn
            self.minimumOut = minimumOut
            self.validFor = validFor
            self.addedAt = addedAt
        }

        enum CodingKeys: String, CodingKey {
            case id, walletID, chainID, sellAssetID, buyAssetID, amountIn, minimumOut, validFor, addedAt, renewOnExpiry, replacesRenewal
        }

        /// A lista gravada antes dos campos da renovacao abre sem eles.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(UUID.self, forKey: .id)
            walletID = try c.decode(UUID.self, forKey: .walletID)
            chainID = try c.decode(String.self, forKey: .chainID)
            sellAssetID = try c.decode(String.self, forKey: .sellAssetID)
            buyAssetID = try c.decode(String.self, forKey: .buyAssetID)
            amountIn = try c.decode(BigUInt.self, forKey: .amountIn)
            minimumOut = try c.decode(BigUInt.self, forKey: .minimumOut)
            validFor = try c.decodeIfPresent(TimeInterval.self, forKey: .validFor)
            addedAt = try c.decode(Date.self, forKey: .addedAt)
            renewOnExpiry = try c.decodeIfPresent(Bool.self, forKey: .renewOnExpiry) ?? false
            replacesRenewal = try c.decodeIfPresent(String.self, forKey: .replacesRenewal)
        }
    }

    public enum Refusal: Error, Equatable, Sendable {
        case zeroAmount
        case sameAsset
        /// A lista e de uma carteira e de uma rede por vez: o lote e um pedido so, numa carteira e numa rede.
        case otherWalletOrChain
        case full
        /// A mesma ordem de novo (par, valores e validade iguais): assinadas no mesmo segundo, as duas teriam o mesmo UID
        /// na CoW, e a autorizacao cobriria duas onde so ha uma.
        case duplicate
    }

    /// O teto de ordens do lote v2 (lote.md 1): 64 Orders compactas de 197 B, mais ate 8 transacoes (as autorizacoes e o
    /// embrulho, que nao entram na lista).
    public static let maximumEntries = ColdBatch.maximumOrders

    /// O teto da lista de uma rede: 64 na EVM (as Orders do lote v2) e no XRP Ledger (64 transacoes), 16 na Stellar (16
    /// transacoes por lote, lote-xrp-stellar.md 1).
    public static func maximumEntries(chainID: String) -> Int {
        chainID == Chain.stellar.id ? ColdLedgerBatch.maximumStellarTransactions : maximumEntries
    }

    public private(set) var entries: [Entry] = []

    public init(entries: [Entry] = []) {
        self.entries = entries
    }

    public mutating func add(_ entry: Entry) throws {
        guard !entry.amountIn.isZero, !entry.minimumOut.isZero else { throw Refusal.zeroAmount }
        guard entry.sellAssetID != entry.buyAssetID else { throw Refusal.sameAsset }
        if let first = entries.first, first.walletID != entry.walletID || first.chainID != entry.chainID { throw Refusal.otherWalletOrChain }
        guard entries.count < Self.maximumEntries(chainID: entry.chainID) else { throw Refusal.full }
        guard !entries.contains(where: { $0.sellAssetID == entry.sellAssetID && $0.buyAssetID == entry.buyAssetID && $0.amountIn == entry.amountIn
            && $0.minimumOut == entry.minimumOut && $0.validFor == entry.validFor }) else { throw Refusal.duplicate }
        entries.append(entry)
    }

    public mutating func remove(_ id: UUID) {
        entries.removeAll { $0.id == id }
    }

    public mutating func removeAll() { entries = [] }

    /// Quanto de cada token a lista vende: a autorizacao exata ao VaultRelayer cobre a soma (mais as ordens ja abertas).
    public var sellTotals: [String: BigUInt] {
        entries.reduce(into: [:]) { $0[$1.sellAssetID, default: BigUInt()] = $0[$1.sellAssetID, default: BigUInt()] + $1.amountIn }
    }
}

/// O envio do "Assinar tudo na Cold", ordem por ordem, depois de todas as assinaturas conferidas: quantas foram, quantas
/// ficam na lista e por que. A recusa da CoW de uma ordem (saldo, preco, prazo) nao derruba as outras: as seguintes
/// continuam. Um erro sem resposta certa para o envio ali (as autorizacoes seguintes teriam nonces depois de uma que pode
/// nao ter saido): a incerta sai da lista (pode estar na CoW) e as que faltam ficam.
public struct ColdBatchSendReport: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case sent
        /// A CoW recusou e disse por que.
        case refused(String)
        /// Sem resposta certa: pode estar na CoW.
        case uncertain(String?)
        /// Nao chegou a ir.
        case notTried
    }

    public private(set) var outcomes: [Outcome]

    public init(count: Int) {
        outcomes = Array(repeating: .notTried, count: count)
    }

    /// Anota a ordem `index`. Devolve se o envio continua para a seguinte.
    @discardableResult
    public mutating func record(_ index: Int, _ outcome: Outcome) -> Bool {
        guard outcomes.indices.contains(index) else { return false }
        outcomes[index] = outcome
        switch outcome {
        case .sent, .refused: return true
        case .uncertain, .notTried: return false
        }
    }

    public var sent: Int { outcomes.filter { $0 == .sent }.count }
    public var refused: Int { outcomes.filter { if case .refused = $0 { return true } else { return false } }.count }
    public var uncertain: Int { outcomes.filter { if case .uncertain = $0 { return true } else { return false } }.count }
    public var notTried: Int { outcomes.filter { $0 == .notTried }.count }
    public var total: Int { outcomes.count }
    public var allSent: Bool { sent == total }
    /// As que ficam na lista para assinar de novo: as recusadas e as que nao foram.
    public var keptInList: [Int] {
        outcomes.indices.filter { if case .refused = outcomes[$0] { return true }; return outcomes[$0] == .notTried }
    }
    /// Os motivos das recusas, sem repeticao, na ordem.
    public var reasons: [String] {
        outcomes.reduce(into: [String]()) { out, outcome in
            if case .refused(let reason) = outcome, !out.contains(reason) { out.append(reason) }
        }
    }
}
