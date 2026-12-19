import EscaliburChains
import EscaliburCold
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import SwiftUI
import UIKit

/// O estado de um envio em andamento.
@MainActor
@Observable
final class SendModel {
    /// `unsure`: assinado e transmitido sem resposta certa da rede (auditoria 2, M3).
    enum Stage: Hashable { case destination, tag, amount, review, sending, done, unsure }

    let wallet: WalletMeta
    var holding: Holding?
    var stage: Stage = .destination
    var destinationText = ""
    var destination: Address.Destination?
    var destinationProblem: String?
    /// Link de pagamento recusado e o texto que ele deixou no campo.
    var linkProblem: (text: String, message: String)?
    var destinationInfo: DestinationInfo?
    var lookalike: String?
    /// Com endereco parecido, os 6 caracteres do meio onde os dois diferem, digitados
    /// pelo dono (auditoria 2, M2: as pontas o atacante copia).
    var lookalikeCheck = ""
    var lookalikeSegment: AddressPoisoning.Segment?
    /// Endereco M da Stellar da mesma conta de um ja usado, com outro ID: o conhecido, e o
    /// que o dono digita (o numero do ID, ou os 6 ultimos lidos na fonte). Um programa que
    /// troca o endereco copiado pode trocar so o ID pelo de uma conta do atacante na mesma
    /// corretora (revisao dos enderecos parecidos, B-6).
    var otherID: AddressPoisoning.SameAccount?
    var otherIDCheck = ""
    /// Para quem esta carteira ja pagou, lido do historico da rede: o endereco
    /// envenenado chega como recebido, entao so os enviados contam.
    var historyRecipients: [String] = []
    /// O historico da rede nao pode ser lido (indexador fora ou recusando o app): sem ele,
    /// o envenenamento de endereco nao tem com o que comparar (auditoria 3, B1).
    var historyUnavailable = false
    /// A leitura do historico terminou, lida ou falha. Antes disso o parecido ainda nao tem
    /// com o que comparar, e o Continuar fica desligado: apertado cedo, ele pulava a
    /// conferencia contra o historico (revisao dos enderecos parecidos).
    var historyLoaded = false
    /// A rede do historico deste envio: a lista de quem ja recebeu so cresce dentro dela, e voltar ao destino nao le de
    /// novo (revisao de seguranca de 06/11/2026).
    var historyChainID: String?
    /// A leitura do historico em curso: o Continuar espera so `historyWait`, e a revisao espera ela terminar.
    var historyReading: Task<Void, Never>?
    /// A leitura terminou, lida ou falha.
    var historySettled = false
    /// A revisao esperando a leitura: a tela diz por que demora.
    var checkingHistory = false
    /// A tela esta conferindo sozinha se a transacao anterior da conta ja confirmou (o primeiro minuto do bloqueio da fila).
    var checkingQueue = false
    /// O bloqueio da fila segue na tela: a conferencia continua de tempos em tempos e apaga o aviso quando a conta solta.
    var queueBlocked = false
    /// O aviso na tela e o do envio ou da troca sem resposta que segura a conta (`UnsureSendLedger`, c-214): `watchUnsureBlock`
    /// confere sozinho, atualiza quanto falta e apaga o aviso quando a conta solta.
    var unsureBlocked = false
    /// Quando a leitura desta rede comecou: o teto da espera da revisao conta daqui, e nao de cada toque.
    var historyStartedAt: ContinuousClock.Instant?

    /// O destino de agora passou pelos passos do Continuar: a consulta (tag, ativacao) e a rede do primeiro envio.
    var destinationStepsDone: Bool { destinationInfo != nil && (!needsNetworkConfirmation || networkConfirmed) }
    /// Primeiro envio sem historico para comparar (ou "Conferir o endereco em todo envio"): os 6 ultimos que o dono digita, ou o
    /// nome inteiro de uma conta NEAR.
    var blindSegment: AddressPoisoning.Segment?
    /// Nome da NEAR: o texto cujo desafio ja nasceu, no toque do Continuar ou na entrada inteira. Digitando, cada comeco ja e
    /// conta valida ("bo" de "bob.near"), e o desafio nascia no segundo caractere. So o texto, sem a rede: colado noutra rede e
    /// trocado para a NEAR pela sugestao, o nome voltava a vista (revisao de seguranca, 09/11/2026).
    var nearArmedFor: String?
    /// Nome da NEAR valido no campo, com o desafio ainda por nascer: o Continuar o faz nascer.
    var nearPending = false
    /// O nome inteiro digitado nao conferiu no toque do Continuar.
    var wholeNameMiss = false
    /// A tag, o memo ou o comentario tinha um segredo e foi apagado: o aviso fica ate o dono digitar outra coisa.
    var tagNotice: String?
    /// Primeiro envio para quem nao e contato nem carteira: o desafio escondido pode nascer quando o prazo do historico vencer.
    var blindPossible = false
    /// O endereco como foi colado: o desafio escondido e conferido nele, com o trecho
    /// escondido na tela, para o dono ler na fonte (revisao da auditoria 4, M-1).
    var blindSource = ""
    var blindCheck = ""
    /// O desafio escondido e o da opcao "Conferir o endereco em todo envio", e nao o do historico
    /// ilegivel: os dois pedem o mesmo trecho, e muda so o texto da tela.
    var everySendCheck = false
    var isFirstSend = false
    var tagText = ""
    /// A tag ou o memo que o QR ou o link trazia: ja no campo, e dito na tela para o dono
    /// conferir (auditoria 4, B5).
    var linkTag: String?
    /// De que destino e a tag do campo (`TagOwner`): o endereco trocado a mao nao herda a tag do contato ou do codigo de
    /// antes (pentest de 07/12/2026).
    var tagOwner = TagOwner()
    /// A tag do destino de antes acabou de sair do campo: a tela diz, ate o dono digitar outra.
    var tagCleared = false
    /// O prazo do pedido de pagamento lido (o `exp` da TON) e o endereco a que ele vale (rodada 3 da auditoria 8).
    var linkExpiry: (address: String, expiresAt: UInt64)?
    var skippedTag = false
    /// O dono abriu o campo opcional de tag, memo ou comentario (auditoria 2, M5).
    var showOptionalTag = false
    /// Endereco de outra rede onde a carteira tem a mesma moeda: um toque troca a rede.
    var networkSuggestion: Holding?
    /// Primeiro envio EVM para este endereco: o dono confirmou que quem recebe aceita a
    /// rede escolhida. O endereco EVM e o mesmo em todas as redes EVM e nao diz qual.
    var networkConfirmed = false

    var needsNetworkConfirmation: Bool {
        guard let chain, let destination, isFirstSend else { return false }
        switch chain.family {
        // Sui e Aptos: "0x" e 64 hex nas duas, e o texto nao diz de qual e.
        case .evm, .sui, .aptos: return true
        // NEAR: a conta implicita e 64 hex, o formato de Sui e Aptos sem o "0x". Colado
        // por engano, vira uma conta NEAR nova que ninguem controla.
        case .near: return Self.isBareHex64(destination.address)
        default: return false
        }
    }

    static func isBareHex64(_ text: String) -> Bool {
        text.count == 64 && text.allSatisfy(\.isHexDigit)
    }
    var amountText = ""
    var sendAll = false
    var spendable: Spendable?
    var feeLevel: FeeLevel = .normal
    var plan: SigningPlan?
    var working = false
    var error: String?
    var resultID: String?
    var status: TransferStatus = .pending
    /// A transacao assinada cuja transmissao nao teve resposta certa. So ela pode ser
    /// transmitida de novo (os mesmos bytes, o mesmo id): remontar pagaria duas vezes.
    var unsureSigned: [SignedTransaction]?
    var unsureDetail: String?
    /// O dono marcou que sabe que o envio nao se desfaz (pedido do dono, 14/10/2026).
    /// Volta a desmarcar a cada plano novo.
    var irreversibleAcknowledged = false
    /// Os dados da rede da revisao foram renovados ali mesmo e o valor ou a taxa mudaram: a
    /// tela diz, e o envio pede o aceite e o deslizar de novo (pedido do dono, 23/10/2026).
    var reviewChanged = false
    /// Renovando os dados da rede na revisao.
    var renewing = false
    /// Sobe quando o deslizar de enviar precisa voltar ao comeco (o envio nao saiu).
    var slideAttempt = 0

    /// A etapa de antes, para o voltar no alto: do valor volta ao endereco (ou a tag).
    var previousStage: Stage? {
        switch stage {
        case .tag: return .destination
        case .amount: return needsTagStep && destination?.tag == nil ? .tag : .destination
        case .review: return .amount
        default: return nil
        }
    }
    /// As ordens limite abertas desta conta que vendem o ativo: o que elas ainda vao
    /// vender nao sai num envio sem cancelar antes (pedido do dono, 14/10/2026).
    var sellingOrders: [OpenOrder] = []
    var showingLockedOrders = false
    /// A lista da 1inch desta conta nao respondeu e nenhuma lista dela foi lida nesta sessao: o reservado em ordens de venda
    /// pode ser maior que o mostrado, e o livre nao e dito como certo.
    var reservedUnread = false
    /// Auditoria 4 de 17/12/2026: a leitura das ordens abertas inteira falhou e nenhuma leitura certa desta carteira, rede e
    /// ativo esta guardada: o reservado nao foi lido, e o disponivel pode ser menor que o mostrado.
    var ordersUnread = false
    /// A carteira, a rede e o ativo da ultima leitura certa das ordens abertas (`sellingOrders` e dela). Outra chave: nada vale.
    var sellingOrdersKey: String?

    /// O que as ordens abertas ainda vao vender deste ativo. As gemeas de uma ordem nas duas vendem o mesmo saldo e contam
    /// uma vez (`SignedOrders.locked`, o mesmo do "livre" da troca; pedido do dono, 14/12/2026): antes o envio reservava o dobro.
    var locked: BigUInt {
        guard let first = sellingOrders.first else { return BigUInt() }
        return SignedOrders.locked(sellingOrders, assetID: first.sellAssetID, chainID: first.chain.id)
    }

    init(wallet: WalletMeta, holding: Holding?) {
        self.wallet = wallet
        self.holding = holding
    }

    var chain: Chain? { holding?.asset.chain }
    var account: DerivedAccount? { chain.flatMap { wallet.account($0) } }

    /// O disponivel que a tela mostra antes de o motor responder quanto da para gastar.
    var availableFallback: BigUInt?

    var amount: BigUInt? {
        guard let holding else { return nil }
        // Enviar tudo antes da conta do motor (ou se ela falhou): o disponivel da tela, e o
        // motor desconta a taxa ao montar. Antes, a tela mostrava 0 (pedido do dono,
        // 16/10/2026).
        if sendAll { return spendable?.amount ?? availableFallback }
        return Fmt.parseAmount(amountText, decimals: holding.asset.decimals)
    }

    /// Sem endereco parecido, nada a conferir. Com ele, so segue quem digitou o trecho
    /// do meio onde o destino difere do conhecido, lendo-o em vez de reconhecer as
    /// pontas. Com a mesma conta e outro ID, quem digitou o ID que quem recebe mostra.
    var lookalikeCleared: Bool {
        if nearPending { return false }
        if let segment = blindSegment {
            guard AddressPoisoning.answers(blindCheck, segment: segment, of: blindSource, chain: chain) else { return false }
        }
        if otherID != nil {
            guard let address = destination?.address, AddressPoisoning.muxedIDConfirmed(otherIDCheck, address: address) else { return false }
        }
        guard lookalike != nil, let address = destination?.address else { return true }
        guard let segment = lookalikeSegment else { return false }
        return AddressPoisoning.answers(lookalikeCheck, segment: segment, of: address, chain: chain)
    }

    /// Um desafio do destino esta na tela (parecido, ID trocado, ou o trecho escondido sem
    /// historico): o campo do endereco colado some e fica so leitura, porque a resposta se
    /// leria nele, o M inteiro em ate tres linhas (segunda revisao dos enderecos parecidos).
    /// "Editar" desfaz o desafio e devolve o campo.
    var challengeOnScreen: Bool {
        destination != nil && (lookalike != nil || otherID != nil || blindSegment != nil)
    }

    /// O desafio na tela e o nome inteiro de uma conta NEAR: a resposta e conferida no toque do Continuar, e nao ao vivo. Ao vivo,
    /// o Continuar acendia no meio do nome verdadeiro, no tamanho de um colado que fosse o comeco dele (revisao de seguranca,
    /// 09/11/2026).
    var wholeNameOnScreen: Bool {
        if lookalike != nil { return lookalikeSegment.map { AddressPoisoning.coversAll($0, of: destination?.address ?? "") } ?? false }
        return blindSegment.map { AddressPoisoning.coversAll($0, of: blindSource) } ?? false
    }

    var wholeNameTyped: Bool { wholeNameOnScreen && !(lookalike != nil ? lookalikeCheck : blindCheck).isEmpty }

    /// O nome da NEAR que entrou inteiro e ainda nao tem o desafio calculado: o historico da rede chegando (ate 4 s, e quem
    /// segura o indexador estica), ou a rede errada com a sugestao da NEAR. O campo e os blocos ficam escondidos, como com o
    /// desafio na tela: a vista, o dono lia o nome trocado e o digitava de memoria (revisao de seguranca, 09/11/2026).
    /// So na NEAR (com destino) ou com o texto que e nome da NEAR (sem destino): o bc1 e o addr1 tambem passam pela gramatica do
    /// nome, e na Bitcoin o campo sumia a toa enquanto o historico chegava.
    var wholeEntryHidden: Bool {
        let text = destinationText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        // Sem destino: o colado inteiro que a sugestao de rede torna destino com um desafio (revisao de seguranca, 09/11/2026). No
        // envio, a rede so muda pela sugestao: sem ela ("vitalik.eth"), esconder so tirava do dono o que ele colou. A sugestao e o
        // Editar ficam fora do campo escondido.
        guard destination != nil, let chain else { return nearArmedFor == text && networkSuggestion != nil }
        guard !historyLoaded else { return false }
        // Nome da NEAR digitado letra a letra fica a vista (o desafio espera o Continuar); armado, escondido.
        if chain.family == .near, AddressPoisoning.wholeNEARName(text, chain: chain) != nil { return nearArmedFor == text }
        // Em toda rede, o desafio escondido pode nascer quando o prazo do historico vencer: a vista, os blocos destacavam o fim, e
        // o dono digitava de memoria quase toda a resposta dos 6 ultimos (revisao de seguranca, 09/11/2026).
        return blindPossible
    }

    var hideDestination: Bool { challengeOnScreen || wholeEntryHidden }

    /// O dono quer mudar o endereco com um desafio na tela: o campo volta vazio, e o desafio
    /// sai junto com o endereco. A tag de antes tambem sai: ela era do destino de antes
    /// (revisao da auditoria 4, B-1).
    func editDestination() {
        destinationText = ""
        destination = nil
        linkProblem = nil
        lookalike = nil
        lookalikeSegment = nil
        lookalikeCheck = ""
        otherID = nil
        otherIDCheck = ""
        blindSegment = nil
        blindCheck = ""
        everySendCheck = false
        nearArmedFor = nil
        nearPending = false
        wholeNameMiss = false
        tagText = ""
        linkTag = nil
        linkExpiry = nil
        tagOwner.reset()
        tagCleared = false
    }

    /// Endereco M da Stellar: o id do cliente ja vai nele, e um memo junto seria um
    /// segundo id disputando o credito (o planejador recusa memo ID com M).
    var isMuxedStellar: Bool {
        guard chain?.family == .stellar, let address = destination?.address else { return false }
        return StellarMuxedAccount(address: address)?.isMuxed == true
    }

    var needsTagStep: Bool {
        guard let chain, chain.destinationTag != .none, !isMuxedStellar else { return false }
        return destinationInfo?.requiresTag == true || KnownExchanges.name(for: destination?.address ?? "") != nil
    }
}

/// E1 a E8: enviar, em tela cheia, sem fechar por gesto no meio de uma assinatura.
struct SendFlow: View {
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    @Environment(\.dismiss) private var dismiss
    let initialAsset: Asset?
    @State private var model: SendModel?
    /// A Solana pela Escalibur Cold: a conta de nonce desta conta ja foi conferida (ou criada) neste envio.
    @State private var solanaPrepared = false

    var body: some View {
        NavigationStack {
            Group {
                if let model {
                    if model.holding == nil {
                        SendAssetPicker { holding in model.holding = holding }
                    } else {
                        if model.wallet.isCold, let chain = model.chain, !ColdOrderBuilder.sendableFromApp(chain) {
                            // A fria numa rede em que o app ainda nao monta o pedido (galeria E, rede que ele nao assina).
                            ColdUnsupportedNetwork(chain: chain) { dismiss() }
                        } else if model.wallet.isCold, let chain = model.chain, model.account?.publicKey.isEmpty ?? false {
                            // Tron e XRP lidos sem a chave publica: o envio nao tem contra o que conferir a assinatura.
                            ColdUnsupportedNetwork(chain: chain, missingKey: true) { dismiss() }
                        } else if model.wallet.isCold, model.chain == .solana, !solanaPrepared, let account = model.account {
                            // O primeiro envio da conta pela fria: antes, a conta de nonce da Escalibur ("Preparar a Solana").
                            ColdSolanaPrepare(wallet: model.wallet, account: account, close: { dismiss() }, ready: { solanaPrepared = true })
                        } else {
                            SendStages(model: model, close: { dismiss() })
                        }
                    }
                }
            }
            .background(Palette.void.ignoresSafeArea())
            .toolbar {
                // Transmitindo, nao fecha: a tela so some com a resposta da rede.
                if model?.stage != .sending {
                    // Com etapa anterior (a tag, o valor, a revisao), o voltar fica a esquerda e o
                    // fechar vai para a direita (pedido do dono, 23/10/2026: o valor nao tinha como
                    // voltar ao endereco).
                    if let model, model.holding != nil, let back = model.previousStage {
                        ToolbarItem(placement: .topBarLeading) {
                            Button {
                                withAnimation(Motion.crossfade) {
                                    model.error = nil
                                    model.stage = back
                                }
                            } label: {
                                Image(systemName: "chevron.backward").font(.system(size: 16, weight: .semibold)).foregroundStyle(Palette.inkSoft)
                            }
                            .disabled(model.checkingHistory)
                            .accessibilityLabel("Voltar")
                            .accessibilityIdentifier("envio-voltar")
                        }
                    }
                    ToolbarItem(placement: model?.previousStage != nil && model?.holding != nil ? .topBarTrailing : .topBarLeading) {
                        Button { dismiss() } label: {
                            Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.inkSoft)
                        }
                        .accessibilityLabel("Fechar")
                    }
                }
            }
        }
        .interactiveDismissDisabled(model?.stage == .sending)
        .onAppear {
            guard model == nil, let wallet = session.selectedWallet else { return }
            var holding = initialAsset.flatMap { asset in
                asset.chain.flatMap { portfolio.balance($0) }?.holdings.first { $0.asset.id == asset.id }
            }
            #if DEBUG
            // A carteira de teste nao tem saldo em rede EVM, onde um endereco parecido
            // sem checksum se escreve a mao: o teste de envenenamento entra com zero.
            if holding == nil, ["enviar-eth", "envio-incerto"].contains(DebugDemo.screen) { holding = Holding(asset: .native(.ethereum), amount: 0) }
            #endif
            model = SendModel(wallet: wallet, holding: holding)
            #if DEBUG
            // `-tela envio-valor`, `envio-revisao`, `envio-enviando`, `enviado` e `envio-preso`:
            // um envio da carteira de teste ja com destino, para conferir cada etapa. A revisao
            // usa o USDT da Tron: a conta XRP dela teve a chave mestra desligada por quem
            // conhece a frase.
            let stages = ["envio-valor", "envio-revisao", "envio-enviando", "enviado", "envio-preso", "envio-conferir", "envio-revisao-desenho"]
            if stages.contains(DebugDemo.screen ?? "") {
                let usdt = TokenRegistry.tokens.first { $0.chainID == "tron" && $0.symbol == "USDT" }
                let review = DebugDemo.screen == "envio-revisao"
                let held = review && usdt != nil ? Holding(asset: usdt!, amount: BigUInt(8_250_350_000)) : Holding(asset: .native(.xrpl), amount: BigUInt(2_267_600_000))
                let chain: Chain = review ? .tron : .xrpl
                let demo = SendModel(wallet: wallet, holding: held)
                demo.destinationText = review ? "TLa2f6VPqDgRE67v1736s7bJ8Ray5wYjU7" : "rPT1Sjq2YGrBMTttX4GZHjKu9dyfzbpAYe"
                if case .success(let destination) = Address.validate(demo.destinationText, for: chain) { demo.destination = destination }
                demo.amountText = DebugDemo.screen == "envio-valor" ? "123456789012,123456" : (DebugDemo.screen == "envio-preso" ? "500" : "150")
                demo.stage = DebugDemo.screen == "envio-enviando" ? .sending : (DebugDemo.screen == "enviado" ? .done : .amount)
                // A demonstracao entra direto no valor: o historico conta como lido e o destino como consultado.
                demo.historyLoaded = true
                demo.historySettled = true
                demo.destinationInfo = DestinationInfo()
                if DebugDemo.screen == "envio-conferir" {
                    demo.destination = nil
                    demo.stage = .destination
                }
                // `-tela envio-revisao-desenho`: so o rodape da revisao (o aceite e o deslizar de
                // enviar), sem plano: as contas da carteira de teste com saldo foram mexidas por quem
                // conhece a frase, e nenhuma rede monta um envio delas.
                if DebugDemo.screen == "envio-revisao-desenho" { demo.stage = .review }
                if DebugDemo.screen == "envio-preso", let rlusd = TokenRegistry.tokens.first(where: { $0.chainID == "xrpl" && $0.symbol == "RLUSD" }) {
                    demo.sellingOrders = [OpenOrder(id: "demo", chain: .xrpl, sellAssetID: Asset.native(.xrpl).id, buyAssetID: rlusd.id,
                                                    remainingSell: BigUInt(2_000_000_000), minimumBuy: BigUInt(3_000_000_000),
                                                    expiresAt: Date().addingTimeInterval(6 * 86_400), sources: 1, cancellations: [.onchain])]
                    demo.showingLockedOrders = true
                }
                model = demo
            }
            // `-tela envio-revisao-near`: a revisao de verdade de 1 NEAR para a conta "aurora" (a
            // carteira de teste tem NEAR, e as contas dela na Tron e no XRP Ledger foram mexidas por
            // quem conhece a frase): o deslizar de enviar e a renovacao dos dados da rede.
            if DebugDemo.screen == "envio-revisao-near" {
                let held = Chain.all.first(where: { $0.id == "near" }).flatMap { near in
                    portfolio.balance(near)?.holdings.first { $0.asset == .native(near) }
                }
                if let held, let near = held.asset.chain {
                    let demo = SendModel(wallet: wallet, holding: held)
                    demo.destinationText = "aurora"
                    if case .success(let destination) = Address.validate(demo.destinationText, for: near) { demo.destination = destination }
                    demo.amountText = "1"
                    demo.stage = .amount
                    demo.historyLoaded = true
                    demo.historySettled = true
                    demo.destinationInfo = DestinationInfo()
                    model = demo
                }
            }
            // `-fria -fria-escolhida -tela envio-fria-revisao` (e `envio-fria-enviando`): o envio da galeria E pela carteira
            // fria, com um plano de verdade do planejador sobre a conta dela (a moeda e de mentira: o simulador nao fala com a rede).
            if ["envio-fria-revisao", "envio-fria-enviando"].contains(DebugDemo.screen ?? ""), wallet.isCold, let plan = ColdDemo.sendPlan(wallet) {
                let demo = SendModel(wallet: wallet, holding: Holding(asset: .native(.bitcoin), amount: BigUInt(4_821_055)))
                demo.destinationText = ColdDemo.destination
                if case .success(let destination) = Address.validate(demo.destinationText, for: .bitcoin) { demo.destination = destination }
                demo.amountText = "0,0025"
                demo.historyLoaded = true
                demo.historySettled = true
                demo.destinationInfo = DestinationInfo()
                demo.plan = plan
                demo.stage = DebugDemo.screen == "envio-fria-revisao" ? .review : .sending
                model = demo
            }
            // A tela de transmissao sem resposta certa, para conferir o desenho.
            if DebugDemo.screen == "envio-incerto" {
                model?.resultID = "0x" + String(repeating: "ab", count: 32)
                model?.unsureDetail = "Não foi possível falar com a rede Ethereum agora."
                model?.stage = .unsure
            }
            #endif
        }
    }
}

/// E1: uma linha por ativo **por rede**, porque todo envio acontece numa rede.
struct SendAssetPicker: View {
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    let onPick: (Holding) -> Void
    @State private var query = ""
    @State private var receiving = false
    /// Moeda custom numa rede que ainda nao envia custom: o motivo, num alerta.
    @State private var blocked: (symbol: String, reason: String)?
    /// O contrato colado de um token que a carteira tem fora da lista, ou que nada aqui conhece: o Adicionar moeda (pedido do
    /// dono, 14/12/2026).
    @State private var adding: ContractAddPick?

    /// O toque num saldo: a custom numa rede que ainda nao envia custom mostra o motivo.
    private func pick(_ holding: Holding) {
        let unavailable = holding.asset.isCustom ? holding.asset.chain.flatMap(CustomToken.sendUnavailableReason) : nil
        if let unavailable { blocked = (holding.asset.symbol, unavailable) } else { onPick(holding) }
    }

    var body: some View {
        let holdings = Chain.all.compactMap { portfolio.balance($0) }.flatMap(\.holdings).filter { !$0.amount.isZero }
        // O contrato colado (pedido do dono, 14/12/2026): so os saldos com esse contrato (a lista verificada e as custom); o token
        // que a carteira tem fora da lista e o contrato que nada aqui conhece abrem o Adicionar moeda, e so depois enviam.
        let contract = ContractSearch.isContract(query)
        let heldIDs = Set(holdings.map(\.asset.id))
        let filtered = query.isEmpty ? holdings : holdings.filter { $0.asset.symbol.localizedCaseInsensitiveContains(query) }
        VStack(alignment: .leading, spacing: 0) {
            // So os saldos seguram a tela: as cotacoes e o reconhecimento dos tokens chegam depois, sem mudar o que ha para
            // enviar. Com algum saldo ainda lendo ou repetindo, nunca "nada para enviar" (09/12/2026).
            if holdings.isEmpty && portfolio.readingBalances {
                Text("Escolha o que enviar").typeStyle(.title).foregroundStyle(Palette.ink).padding(.horizontal, Space.gutter)
                HStack(spacing: Space.sm) {
                    ProgressView().tint(Palette.inkSoft)
                    Text("Lendo os saldos desta carteira.").typeStyle(.body).foregroundStyle(Palette.inkSoft)
                }
                .padding(Space.gutter)
                Spacer()
            } else if holdings.isEmpty {
                empty
            } else {
                Text("Escolha o que enviar").typeStyle(.title).foregroundStyle(Palette.ink).padding(.horizontal, Space.gutter)
                TextField("", text: $query, prompt: Text("Buscar").foregroundColor(Palette.inkDead))
                    .typeStyle(.body).foregroundStyle(Palette.ink)
                    .padding(.horizontal, Space.md).frame(height: 44)
                    .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
                    .padding(.horizontal, Space.gutter).padding(.top, Space.md)
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if contract {
                            ContractMatchRows(query: query, chains: ContractSearch.accountChains(session), keep: { match in
                                switch match.source {
                                case .listed, .custom: return match.asset.map { heldIDs.contains($0.id) } ?? false
                                case .held, .unknown: return true
                                case .traded, .catalog: return false
                                }
                            }, surface: .void, ringColor: Palette.void, trailing: { asset in
                                holdings.first { $0.asset.id == asset.id }.map { Fmt.crypto(portfolio.available($0), decimals: asset.decimals) }
                            }) { match in
                                if let asset = match.asset, let holding = holdings.first(where: { $0.asset.id == asset.id }) {
                                    pick(holding)
                                } else if match.source == .held || match.source == .unknown {
                                    adding = ContractAddPick(match)
                                }
                            }
                        } else {
                            ForEach(filtered, id: \.asset.id) { holding in
                                let unavailable = holding.asset.isCustom ? holding.asset.chain.flatMap(CustomToken.sendUnavailableReason) : nil
                                Button { pick(holding) } label: {
                                    HStack(spacing: Space.sm) {
                                        CoinLogo(coingeckoID: holding.asset.coingeckoID, symbol: holding.asset.symbol, size: 40, network: holding.asset.chain,
                                                 unverified: !holding.asset.isVerified, logoAsset: holding.asset.isVerified ? nil : holding.asset)
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 6) {
                                                Text(verbatim: holding.asset.symbol).typeStyle(.row).foregroundStyle(Palette.ink)
                                                if let badge = TokenBadge(custom: holding.asset) { badge }
                                            }
                                            Text(unavailable == nil
                                                 ? "na \(holding.asset.chain?.name ?? "") · \(Fmt.crypto(portfolio.available(holding), decimals: holding.asset.decimals))"
                                                 : "na \(holding.asset.chain?.name ?? "") · envio indisponível")
                                                .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                                        }
                                        Spacer()
                                        if let price = portfolio.price(of: holding.asset) {
                                            Text(Fmt.fiat(Fmt.double(holding.amount, decimals: holding.asset.decimals) * price, session.currency))
                                                .typeStyle(.row).foregroundStyle(Palette.ink)
                                        }
                                    }
                                    .padding(.horizontal, Space.gutter).frame(minHeight: Height.row)
                                }
                                .buttonStyle(RowStyle())
                            }
                        }
                    }
                    .padding(.top, Space.xs)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.top, Space.md)
        .sheet(item: $adding) { item in
            NavigationStack { AddCustomTokenView(preset: item.preset) { adding = nil } }
                .presentationBackground(Palette.void)
        }
        .task(id: session.selectedWallet?.id) { await portfolio.ensureLoaded(session.selectedWallet, session: session) }
        .whiteAlert("Envio de \(blocked?.symbol ?? "") indisponível", isPresented: Binding(get: { blocked != nil }, set: { if !$0 { blocked = nil } })) {
            Button("Entendi", role: .cancel) { blocked = nil }
        } message: {
            Text(blocked?.reason ?? "")
        }
    }

    /// Carteira sem saldo: a ilustracao de nada para enviar e o caminho para receber.
    private var empty: some View {
        VStack(spacing: 0) {
            EmptySendArt(height: 280).padding(.top, Space.sm)
            VStack(spacing: Space.sm) {
                Text("Ainda não há ativos para enviar").typeStyle(.title).foregroundStyle(Palette.ink)
                Text("Quando chegar saldo nesta carteira, ele aparece aqui para você escolher o que enviar.")
                    .typeStyle(.body).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.center)
            .padding(.top, Space.md)
            Spacer(minLength: Space.md)
            PrimaryButton(title: String(localized: "Receber")) { receiving = true }
        }
        .padding(.horizontal, Space.gutter)
        .padding(.bottom, Space.xs)
        .sheet(isPresented: $receiving) { ReceiveSheet(preselected: nil) }
    }
}

/// As etapas depois de escolhido o ativo.
struct SendStages: View {
    @Environment(AppSession.self) private var session
    @Environment(AuthCoordinator.self) private var auth
    @Environment(Portfolio.self) private var portfolio
    @Environment(\.scenePhase) private var scenePhase
    @Bindable var model: SendModel
    let close: () -> Void
    @State private var scanning = false
    @State private var pickingWallet = false
    /// O Receber aberto de dentro do valor, ja na moeda que paga a taxa desta rede (`Spendable.feeShortfall`).
    @State private var receivingFee = false
    /// O slider da tela de valor, de 0 a 1 do disponivel.
    @State private var sliderFraction: Double = 0
    /// O teclado do valor: tocar fora fecha, e o OK em cima dele tambem.
    @FocusState private var amountFocused: Bool
    /// A assinatura pela Escalibur Cold em andamento (a carteira fria): os toques, por cima da revisao.
    @State private var coldSign: ColdSignModel?

    private var engine: (any SendEngine)? { model.chain.flatMap { SendEngines.engine(for: $0) } }

    var body: some View {
        Group {
            switch model.stage {
            case .destination: destinationStage.task(id: model.chain?.id) {
                await loadHistoryRecipients()
                #if DEBUG
                // `-tela envio-conferir`: o destino ja colado passa pela validacao, com o desafio.
                if DebugDemo.screen == "envio-conferir", model.destination == nil { validate() }
                #endif
            }
            case .tag: tagStage
            case .amount: amountStage
            case .review: reviewStage
            case .sending, .done: statusStage
            case .unsure: unsureStage
            }
        }
        .padding(.horizontal, Space.gutter)
        .padding(.top, Space.md)
        .padding(.bottom, Space.xs)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(Motion.crossfade, value: model.stage)
        // De volta ao destino, por qualquer caminho (o voltar, a revisao, o deslizar, uma leitura tardia), os desafios, a
        // rede do primeiro envio e a consulta recomecam, iguais aos do Android (rodada 19 da revisao de seguranca, 06/11/2026).
        .onChange(of: model.stage) { old, new in
            if new == .destination, old != .destination { validate() }
        }
        .sheet(isPresented: $scanning) {
            QRScannerSheet { text in
                scanning = false
                apply(PaymentURI.read(text))
            }
        }
        .sheet(isPresented: $pickingWallet) { ownWalletsSheet }
        // A folha "Remover contrato desta conta" do aviso de delegacao fica aqui, e nao no botao que some com a marca (A5).
        .removeDelegationHost()
    }

    /// As outras carteiras deste app com conta nesta rede: o endereco vem da propria
    /// carteira, nada de colar. A que so observa fica de fora: ela nao e sua chave, e
    /// "observe meu endereco e deposite nele" e golpe (pentest de 14/10/2026). A que ainda
    /// nao tem copia conferida tambem: ela nao recebe por caminho nenhum (auditoria 4, C7-01).
    private var ownWallets: [(wallet: WalletMeta, address: String)] {
        guard let chain = model.chain else { return [] }
        return otherWallets(chain).compactMap { $0.block == nil ? ($0.wallet, $0.address) : nil }
    }

    /// As barradas, com o motivo: aparecem na mesma lista, apagadas e sem toque (pedido do dono, 07/12/2026: elas sumiam sem
    /// explicacao). Nenhuma regra mudou; so ficaram visiveis.
    private var blockedWallets: [(wallet: WalletMeta, block: OwnWalletBlock)] {
        guard let chain = model.chain else { return [] }
        return otherWallets(chain).compactMap { item in item.block.map { (item.wallet, $0) } }
    }

    /// Todas as outras carteiras deste app, cada uma com a primeira regra que a barra (`OwnWalletBlock`, a mesma do Android).
    private func otherWallets(_ chain: Chain) -> [(wallet: WalletMeta, address: String, block: OwnWalletBlock?)] {
        let current = session.selectedWallet?.id
        return session.metadata.wallets.filter { $0.id != current }.map { wallet in
            let address = wallet.account(chain)?.address ?? ""
            let block = OwnWalletBlock.first(
                signs: wallet.signs, hasAccount: !address.isEmpty, hasBackup: wallet.hasBackup,
                // A carteira com a Tron em outra chave nao e sua em rede nenhuma: quem trocou a
                // chave tem as palavras (revisao de seguranca de 01/11/2026).
                // Nem a conta com outra chave ou contrato no controle nesta rede: o que entrar nela pode sair sem a
                // assinatura do dono, e aqui ele nao ve o aviso do Receber (auditoria 8, 14/11/2026).
                foreignControl: wallet.tronForeignControl == true || wallet.foreignControl(on: chain) != nil,
                // Nem a importada que nunca foi conferida (rodada 5 da auditoria 8).
                controlChecked: wallet.controlChecked(on: chain)
            )
            return (wallet, address, block)
        }
    }

    private var ownWalletsSheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: String(localized: "Minhas carteiras")) { pickingWallet = false }
            ScrollView {
                VStack(alignment: .leading, spacing: Space.xs) {
                    if ownWallets.isEmpty, blockedWallets.isEmpty {
                        Text(model.chain.map { $0.id == "xrpl" ? String(localized: "Nenhuma outra carteira deste app tem conta no \($0.name).") : String(localized: "Nenhuma outra carteira deste app tem conta na \($0.name).") }
                             ?? String(localized: "Nenhuma outra carteira deste app tem conta nesta rede."))
                            .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(ownWallets, id: \.wallet.id) { item in
                        Button {
                            armNEAR(item.address)
                            model.destinationText = item.address
                            model.tagText = ""
                            pickingWallet = false
                            validate()
                        } label: {
                            HStack(spacing: Space.sm) {
                                Image(systemName: "wallet.bifold")
                                    .font(.system(size: 17, weight: .semibold)).foregroundStyle(Palette.inkSoft)
                                    .frame(width: 36, height: 36).background(Circle().fill(Palette.rail))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: item.wallet.name).typeStyle(.row).foregroundStyle(Palette.ink)
                                    Text(verbatim: Fmt.address(item.address, chain: model.chain)).typeStyle(.monoSmall).foregroundStyle(Palette.inkSoft)
                                    // Entre a carteira de sempre e a com passphrase, o envio fica na blockchain e liga as
                                    // duas (revisao de seguranca de 24/10/2026): o aviso antes de escolher.
                                    if item.wallet.passphraseWallet != (session.selectedWallet?.passphraseWallet ?? false) {
                                        Text("Quem tiver só as palavras vê este envio e o saldo da carteira com passphrase, sem poder movê-lo.")
                                            .typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                                            .padding(.top, 2)
                                    }
                                }
                                Spacer()
                                Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                            }
                            .padding(Space.sm)
                            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("minha-carteira-\(item.wallet.name)")
                    }
                    // As que nao podem receber por aqui: apagadas, sem toque, com o motivo embaixo.
                    ForEach(blockedWallets, id: \.wallet.id) { item in
                        HStack(spacing: Space.sm) {
                            Image(systemName: "wallet.bifold")
                                .font(.system(size: 17, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                                .frame(width: 36, height: 36).background(Circle().fill(Palette.rail))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: item.wallet.name).typeStyle(.row).foregroundStyle(Palette.inkMuted)
                                Text(verbatim: item.block.reason).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                        }
                        .padding(Space.sm)
                        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body.opacity(0.5)))
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("minha-carteira-barrada-\(item.wallet.name)")
                    }
                }
                .padding(.horizontal, Space.gutter)
                .padding(.top, Space.md)
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Palette.void)
    }

    private var header: some View {
        HStack(spacing: Space.sm) {
            if let holding = model.holding {
                CoinLogo(coingeckoID: holding.asset.coingeckoID, symbol: holding.asset.symbol, size: 32, network: holding.asset.chain,
                         unverified: !holding.asset.isVerified, logoAsset: holding.asset.isVerified ? nil : holding.asset)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Enviar \(model.holding?.asset.symbol ?? "")").typeStyle(.title).foregroundStyle(Palette.ink)
                    if let badge = TokenBadge(custom: model.holding?.asset) { badge }
                }
                if let chain = model.chain { Text("pela rede \(chain.name)").typeStyle(.note).foregroundStyle(Palette.inkSoft) }
            }
        }
    }

    // MARK: E2 Para

    private var destinationStage: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                Text("Para").typeStyle(.note).foregroundStyle(Palette.inkSoft).padding(.top, Space.lg)
                if model.hideDestination {
                    HiddenAddressField { model.editDestination() }
                        .padding(.top, Space.xs)
                } else {
                    TextField("", text: $model.destinationText, prompt: Text("Endereço").foregroundColor(Palette.inkDead), axis: .vertical)
                        .font(TypeStyle.mono.font).foregroundStyle(Palette.ink)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .lineLimit(1...3)
                        .padding(Space.md)
                        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
                            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1)))
                        .padding(.top, Space.xs)
                    HStack(spacing: Space.xs) {
                        AppPasteButton { text in
                            let reading = PaymentURI.read(text)
                            // A frase ou a chave colada sai tambem da area de transferencia, pela mesma regra do Android (revisao de
                            // seguranca, 09/11/2026).
                            if PrivateKeyGuard.clipboardHasSecret(text, on: model.chain) { Pasteboard.clearSecret() }
                            apply(reading)
                        }
                        .labelStyle(.titleOnly).tint(Palette.rail).buttonBorderShape(.capsule)
                        Button { scanning = true } label: {
                            Label("Ler QR", systemImage: "qrcode.viewfinder").typeStyle(.label)
                                .padding(.horizontal, Space.sm).frame(height: 34)
                                .background(Capsule(style: .continuous).fill(Palette.rail))
                        }
                        .foregroundStyle(Palette.ink)
                        if session.metadata.wallets.count > 1 {
                            Button { pickingWallet = true } label: {
                                Label("Minhas carteiras", systemImage: "wallet.bifold").typeStyle(.label)
                                    .padding(.horizontal, Space.sm).frame(height: 34)
                                    .background(Capsule(style: .continuous).fill(Palette.rail))
                            }
                            .foregroundStyle(Palette.ink)
                            .accessibilityIdentifier("minhas-carteiras")
                        }
                    }
                    .padding(.top, Space.xs)
                }

                validationLine.padding(.top, Space.sm)
                optionalTag.id("tag-opcional")

                if let lookalike = model.lookalike, let destination = model.destination, let chain = model.chain {
                    // Parecido com nome da NEAR: o aviso e o do nome, e o desafio, o nome colado inteiro, a vista acima (revisao de
                    // seguranca, 08/11/2026).
                    let wholeLookalike = model.lookalikeSegment.map { AddressPoisoning.coversAll($0, of: destination.address) } ?? false
                    Banner(kind: .caution,
                           title: wholeLookalike ? String(localized: "Nome parecido com um que você já usou") : String(localized: "Endereço parecido com um que você já usou"),
                           message: wholeLookalike ? String(localized: "Golpistas registram por centavos nomes assim, para o envio cair na conta deles.")
                                                   : String(localized: "As pontas são iguais, o meio é diferente. Golpistas mandam centavos de um endereço assim para ele aparecer no seu histórico."))
                        .padding(.top, Space.md)
                    VStack(alignment: .leading, spacing: Space.sm) {
                        // O nome colado escondido, como no desafio escondido: a vista, quem copiasse da tela passava (revisao de
                        // seguranca, 09/11/2026). O conhecido fica a vista.
                        MarkedAddress(label: String(localized: "Você colou"), address: destination.address, segment: model.lookalikeSegment,
                                      masked: wholeLookalike)
                        comparedAddress(KnownAddress.label(lookalike, chain: chain, session: session, history: model.historyRecipients), lookalike,
                                        AddressPoisoning.differingSegment(lookalike, from: destination.address, chain: chain))
                    }
                    .padding(.top, Space.sm)
                    Text(wholeLookalike
                         ? String(localized: "Para seguir, digite o nome inteiro da conta, com o final (como .near), lendo no lugar de onde você copiou o endereço.")
                         : String(localized: "Para seguir, digite os 6 caracteres marcados do endereço que você colou."))
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft).padding(.top, Space.sm)
                        .fixedSize(horizontal: false, vertical: true)
                    if AddressPoisoning.caseMatters(destination.address, chain: chain) { CaseNote().padding(.top, Space.xxs) }
                    // Acima do campo: abaixo, o teclado e o Continuar o cobriam.
                    if model.wholeNameMiss { WholeNameMiss().padding(.top, Space.xs) }
                    CharacterBoxes(text: $model.lookalikeCheck, count: model.lookalikeSegment?.length ?? 6,
                                   limit: wholeLookalike ? AddressPoisoning.wholeNameLimit : nil, identifier: "conferir-trecho-endereco")
                        .padding(.top, Space.sm)
                        .id("campo-do-desafio")
                }

                if let known = model.otherID, let destination = model.destination, let chain = model.chain {
                    OtherIDCheck(pasted: destination.address, known: known,
                                 knownLabel: KnownAddress.label(known.known, chain: chain, session: session, history: model.historyRecipients),
                                 check: $model.otherIDCheck)
                        .padding(.top, Space.md)
                }

                if model.lookalike == nil, let segment = model.blindSegment, model.destination != nil {
                    // Na NEAR com nome, o trecho e o nome inteiro, com o registro (revisao de seguranca, 08/11/2026).
                    let wholeName = AddressPoisoning.coversAll(segment, of: model.blindSource)
                    if model.everySendCheck {
                        Banner(kind: .neutral, title: String(localized: "Conferência do endereço"),
                               message: wholeName ? String(localized: "Você pediu para conferir o endereço em todo envio. O nome da conta está escondido.")
                                                  : String(localized: "Você pediu para conferir o endereço em todo envio. Os 6 últimos caracteres estão escondidos."),
                               plain: true)
                            .padding(.top, Space.md)
                    } else {
                        Banner(kind: .neutral, title: String(localized: "Primeiro envio para este endereço"),
                               message: String(localized: "O histórico desta rede não pôde ser lido agora, então o app não consegue comparar com os endereços que você já usou. Confira o endereço com quem vai receber."))
                            .padding(.top, Space.md)
                    }
                    MarkedAddress(label: String(localized: "Você colou"), address: model.blindSource, segment: segment, masked: true).padding(.top, Space.sm)
                    Text(wholeName
                         ? String(localized: "Para seguir, digite o nome inteiro da conta, com o final (como .near), lendo no lugar de onde você copiou o endereço.")
                         : String(localized: "Para seguir, digite os 6 últimos caracteres, lendo no lugar de onde você copiou o endereço."))
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft).padding(.top, Space.sm)
                        .fixedSize(horizontal: false, vertical: true)
                    if let chain = model.chain, AddressPoisoning.caseMatters(model.blindSource, chain: chain) { CaseNote().padding(.top, Space.xxs) }
                    // Acima do campo: abaixo, o teclado e o Continuar o cobriam.
                    if model.wholeNameMiss { WholeNameMiss().padding(.top, Space.xs) }
                    CharacterBoxes(text: $model.blindCheck, count: segment.length, limit: wholeName ? AddressPoisoning.wholeNameLimit : nil,
                                   identifier: "conferir-meio-endereco")
                        .padding(.top, Space.sm)
                        .id("campo-do-desafio")
                }

                networkConfirmation
                contacts.padding(.top, Space.lg)
            }
            .padding(.bottom, Space.lg)
            // Na pilha, e nao no campo: o campo some com um desafio na tela, e o "Editar"
            // que o devolve vazio tem de validar de novo.
            // O endereco que entra inteiro pelo Colar do menu do campo: o desafio do nome nasce na hora, como no colar, no QR e
            // nos contatos. So a digitacao, letra a letra, espera o Continuar.
            .onChange(of: model.destinationText) { old, new in
                // Colado pelo menu do sistema: com um segredo, a area de transferencia esvazia tambem (o campo esvazia na validacao),
                // como no Colar do app (revisao de seguranca, 09/11/2026).
                if new.count > old.count + 1, PrivateKeyGuard.clipboardHasSecret(new, on: model.chain) { Pasteboard.clearSecret() }
                if AddressPoisoning.enteredWhole(from: old, to: new) { armNEAR(new) }
                validate()
            }
            .onChange(of: model.blindCheck) { _, _ in model.wholeNameMiss = false }
            .onChange(of: model.lookalikeCheck) { _, _ in model.wholeNameMiss = false }
        }
        .scrollDismissesKeyboard(.interactively)
        // Com o teclado aberto, o Continuar cobria a tag opcional logo abaixo do endereco
        // (visto no teste de interface): com o endereco valido, a tela sobe ate ela. Com
        // aviso de endereco parecido, fica onde esta, para o aviso nao sair de vista.
        .onChange(of: model.destination?.address) { _, address in
            guard address != nil, model.chain.map({ $0.destinationTag != .none }) == true, !model.needsTagStep,
                  model.lookalike == nil, model.otherID == nil, model.blindSegment == nil else { return }
            withAnimation(Motion.fade) { proxy.scrollTo("tag-opcional", anchor: .bottom) }
        }
        // O nome que nao conferiu: a mensagem entra acima do campo e o empurrava para tras do Continuar.
        .onChange(of: model.wholeNameMiss) { _, miss in
            guard miss else { return }
            withAnimation(Motion.fade) { proxy.scrollTo("campo-do-desafio", anchor: .bottom) }
        }
        }
        .safeAreaInset(edge: .bottom) {
            PrimaryButton(title: String(localized: "Continuar"),
                          enabled: model.destination != nil && model.historyLoaded && (model.lookalikeCleared || model.nearPending || model.wholeNameTyped)
                          && tagProblem == nil && (!model.needsNetworkConfirmation || model.networkConfirmed),
                          loading: model.working || (model.destination != nil && !model.historyLoaded)) {
                Task { await continueTapped() }
            }
            .padding(.top, Space.xs)
            .background(Palette.void)
        }
    }

    @ViewBuilder
    private var validationLine: some View {
        if let problem = model.destinationProblem {
            VStack(alignment: .leading, spacing: Space.sm) {
                Text(problem).typeStyle(.note).foregroundStyle(Palette.down).fixedSize(horizontal: false, vertical: true)
                if let suggestion = model.networkSuggestion, let other = suggestion.asset.chain {
                    SecondaryButton(title: String(localized: "Enviar \(suggestion.asset.symbol) pela \(other.name)")) { switchNetwork(to: suggestion) }
                }
            }
        } else if let destination = model.destination, let chain = model.chain {
            VStack(alignment: .leading, spacing: 2) {
                // O endereco como ele vai para a transacao, com o comeco e o fim marcados
                // para conferir contra a origem. Com um desafio na tela, ele some com o campo:
                // o fim do ID e o trecho escondido se leriam aqui.
                if !model.hideDestination {
                    AddressBlocks(address: destination.address).padding(.bottom, Space.xxs)
                }
                Text(KnownExchanges.name(for: destination.address).map { String(localized: "\($0), endereço de depósito") }
                     ?? (chain.id == "xrpl" ? String(localized: "Endereço do \(chain.name)") : String(localized: "Endereço da \(chain.name)")))
                    .typeStyle(.note).foregroundStyle(Palette.up)
                if let tag = destination.tag {
                    Text("A tag de destino \(String(tag)) veio junto no endereço.").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                }
                if model.isFirstSend {
                    Text("Primeira vez que você envia para este endereço.").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                }
            }
        }
    }

    @ViewBuilder
    private var contacts: some View {
        let saved = session.metadata.contacts.filter { $0.chainID == model.chain?.id }
        if !saved.isEmpty {
            Text("Endereços salvos").typeStyle(.note).foregroundStyle(Palette.inkSoft)
            ForEach(saved) { contact in
                Button {
                    armNEAR(contact.address)
                    model.destinationText = contact.address
                    model.tagText = contact.tag ?? ""
                    model.tagCleared = false
                    // A tag do contato e deste endereco: a validacao que vem em seguida nao a apaga.
                    if let chain = model.chain { model.tagOwner.claim(contact.address, chain: chain) }
                    guardTag(model.tagText)
                    validate()
                } label: {
                    HStack {
                        Text(verbatim: contact.name).typeStyle(.row).foregroundStyle(Palette.ink)
                        Spacer()
                        Text(verbatim: Fmt.address(contact.address, chain: model.chain)).typeStyle(.monoSmall).foregroundStyle(Palette.inkSoft)
                    }
                    .frame(minHeight: Height.rowCompact)
                }
            }
        }
    }

    /// A mesma moeda na rede do endereco colado, se a carteira tem saldo dela la. Na EVM
    /// o endereco nao diz a rede: com o token em varias, a Ethereum primeiro, e a etapa
    /// seguinte pede a confirmacao da rede.
    private func networkSuggestion(for other: Chain) -> Holding? {
        // Moeda custom nunca troca de rede pelo simbolo: outro contrato com o mesmo nome
        // e outro token.
        guard let current = model.holding?.asset, current.isVerified else { return nil }
        let holdings = Chain.all.compactMap { portfolio.balance($0) }.flatMap(\.holdings).filter { !$0.amount.isZero && $0.asset.isVerified }
        let candidates = holdings.filter { holding in
            guard let chain = holding.asset.chain else { return false }
            let sameNetwork = other.family == .evm ? chain.family == .evm : chain.id == other.id
            let sameCoin = current.coingeckoID.map { $0 == holding.asset.coingeckoID } ?? (holding.asset.symbol == current.symbol)
            return sameNetwork && sameCoin
        }
        return candidates.first { $0.asset.chainID == other.id } ?? candidates.first
    }

    private func switchNetwork(to holding: Holding) {
        model.holding = holding
        model.networkSuggestion = nil
        model.amountText = ""
        model.sendAll = false
        // O historico era da rede de antes: zerado aqui, e nao so na leitura da nova, o nome colado nao aparece nem um quadro, e
        // uma leitura da rede de antes que chegue depois nao vale (revisao de seguranca, 09/11/2026; o trocarRede do Android
        // faz igual).
        model.historyReading?.cancel()
        model.historyChainID = nil
        model.historyLoaded = false
        model.historyUnavailable = false
        model.historySettled = false
        model.historyRecipients = []
        validate()
    }

    /// Primeiro envio EVM para este endereco: a rede em destaque, e a confirmacao de que
    /// quem recebe aceita esta rede. Exchange costuma aceitar um token so em algumas.
    @ViewBuilder
    private var networkConfirmation: some View {
        if model.needsNetworkConfirmation, let chain = model.chain, let holding = model.holding {
            VStack(alignment: .leading, spacing: Space.sm) {
                HStack(spacing: Space.sm) {
                    NetworkBadge(chain: chain, size: 28, ring: .clear)
                    Text("Envio pela rede \(chain.name)").typeStyle(.row).foregroundStyle(Palette.ink)
                }
                Text(Self.networkConfirmationNote(chain, symbol: holding.asset.symbol))
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                Toggle(isOn: $model.networkConfirmed) {
                    Text(chain.family == .near ? String(localized: "Este endereço é de uma conta NEAR") : String(localized: "Quem vai receber aceita \(holding.asset.symbol) pela \(chain.name)"))
                        .typeStyle(.note).foregroundStyle(Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // Verde, como os outros interruptores de confirmacao (pedido do dono, 22/10/2026).
                .tint(Palette.success)
                .accessibilityIdentifier("confirmar-rede")
            }
            .padding(Space.md)
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
                .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1)))
            .padding(.top, Space.md)
        }
    }

    static func networkConfirmationNote(_ chain: Chain, symbol: String) -> String {
        switch chain.family {
        case .sui:
            return String(localized: "Endereços Sui têm o mesmo formato dos endereços Aptos, então o endereço não diz a rede. Se quem vai receber espera o valor pela Aptos ou por outra rede, ele não chega.")
        case .aptos:
            return String(localized: "Endereços Aptos têm o mesmo formato dos endereços Sui, então o endereço não diz a rede. Se quem vai receber espera o valor pela Sui ou por outra rede, ele não chega.")
        case .near:
            return String(localized: "Contas NEAR sem nome têm 64 letras e números, o mesmo formato de um endereço Sui ou Aptos sem o 0x. Se este endereço é de outra rede, o valor vai para uma conta NEAR que ninguém controla e se perde.")
        default:
            return String(localized: "Endereços EVM são iguais em todas as redes EVM, então o endereço não diz a rede. Se quem vai receber só aceita \(symbol) por outra rede (uma exchange que recebe só pela Ethereum, por exemplo), o valor não chega.")
        }
    }

    /// Um endereco inteiro com o trecho que difere marcado.
    private func comparedAddress(_ label: String, _ address: String, _ segment: AddressPoisoning.Segment?) -> some View {
        MarkedAddress(label: label, address: address, segment: segment)
    }

    /// Os contatos desta rede salvos com tag ou memo: um G com o ID no memo e o mesmo par
    /// (conta, ID) de um M da Stellar (revisao do B-6).
    static func taggedContacts(_ chain: Chain, session: AppSession) -> [(address: String, tag: String)] {
        session.metadata.contacts.filter { $0.chainID == chain.id }.compactMap { contact in contact.tag.map { (address: contact.address, tag: $0) } }
    }

    /// Tudo que o dono pode reconhecer de vista nesta rede: para onde ja enviou, os
    /// contatos, os enderecos das carteiras deste iPhone e o historico lido. A que so
    /// observa fica de fora: o endereco dela nao e do dono (auditoria 4, C7-07). Na familia
    /// EVM, para onde ja enviou e os contatos de todas as redes EVM: o endereco e o mesmo em
    /// todas, e o sosia de um endereco pago na Base engana na Ethereum tambem (revisao de
    /// 01/12/2026). Serve so para o PARECIDO: o primeiro envio continua por rede (`isFirstSend`).
    private func knownAddresses(_ chain: Chain) -> [String] {
        let metadata = session.metadata
        let here = (metadata.sentTo[chain.id] ?? []) + metadata.contacts.filter { $0.chainID == chain.id }.map(\.address)
            + metadata.wallets.filter(\.signs).compactMap { $0.account(chain)?.address } + model.historyRecipients
        // As outras redes de mesmo endereco depois: o parecido mostrado e o desta rede quando houver um.
        let elsewhere = KnownAddress.sameAddressChainIDs(chain).dropFirst().flatMap { id in
            (metadata.sentTo[id] ?? []) + metadata.contacts.filter { $0.chainID == id }.map(\.address)
        }
        return here + elsewhere
    }

    /// Quanto o Continuar espera a leitura do historico da rede (06/11/2026: na Ethereum, o explorador chegava a 20 s).
    /// Passado o prazo, valem o que o app ja guardou e o desafio do trecho do endereco no primeiro envio, como sem
    /// historico; a leitura segue, a revisao espera por ela, e um parecido achado nela volta a pedir a conferencia.
    static let historyWait: Duration = .seconds(4)
    /// O teto da espera da revisao pela leitura. Passado, segue como sem historico.
    static let historyReviewWait: Duration = .seconds(30)

    /// Para quem esta carteira ja pagou nesta rede, do historico da propria rede.
    /// Melhor esforco: sem historico, a lista fica com o que o app guardou.
    private func loadHistoryRecipients() async {
        guard let chain = model.chain, let account = model.wallet.account(chain) else {
            model.historyLoaded = true
            model.historySettled = true
            return
        }
        // Outra rede, ou a primeira: a lista e a leitura recomecam. Na mesma rede, a leitura deste envio vale: voltar ao
        // destino nao le de novo, e a lista so cresce (revisao de seguranca de 06/11/2026).
        if model.historyChainID != chain.id {
            model.historyReading?.cancel()
            model.historyChainID = chain.id
            model.historyRecipients = []
            model.historyUnavailable = false
            model.historySettled = false
            model.historyLoaded = false
            model.historyStartedAt = .now
            let usage = model.wallet.utxoUsage[chain.id]
            model.historyReading = Task {
                let read = try? await ActivitySources.source(for: chain)?.history(chain: chain, account: account, usage: usage)
                guard !Task.isCancelled, model.historyChainID == chain.id, model.chain?.id == chain.id else { return }
                applyHistory(read, chain: chain)
            }
        }
        guard !model.historyLoaded else { return }
        try? await Task.sleep(for: Self.historyWait)
        guard !Task.isCancelled, model.historyChainID == chain.id, model.chain?.id == chain.id, !model.historyLoaded else { return }
        // O prazo passou sem a leitura: soma o historico guardado pela Atividade, e o desafio do primeiro envio.
        addCachedRecipients(chain)
        model.historyUnavailable = true
        model.historyLoaded = true
        if model.destination != nil { validate() }
    }

    /// A leitura do historico, no prazo ou depois dele.
    private func applyHistory(_ read: [ActivityEntry]?, chain: Chain) {
        model.historySettled = true
        let late = model.historyLoaded
        guard let entries = read else {
            guard !late else { return }
            // A leitura falhou antes do prazo (a Plasma, a X Layer e a Sonic, sem fonte de historico, falham na hora): o
            // historico guardado pela Atividade entra do mesmo jeito que no caminho do prazo.
            addCachedRecipients(chain)
            model.historyUnavailable = true
            model.historyLoaded = true
            if model.destination != nil { validate() }
            return
        }
        model.historyRecipients = Array(Set(model.historyRecipients + Self.paidTo(entries)))
        guard late else {
            model.historyUnavailable = false
            model.historyLoaded = true
            if model.destination != nil { validate() }
            return
        }
        // Depois do prazo, o desafio que ja esta na tela fica; um parecido, ou o mesmo M da Stellar com outro ID, achado
        // agora valida de novo, e a revisao e a assinatura voltam ao destino se ele nao estiver conferido.
        if let destination = model.destination, lateFinding(destination.address, chain: chain) {
            validate()
            // Ja no valor ou na revisao: volta ao destino agora, e nao so no Revisar ou no deslizar.
            if [.tag, .amount, .review].contains(model.stage) { model.stage = .destination }
        }
    }

    /// A leitura tardia achou o que o destino de agora ainda nao conferiu.
    private func lateFinding(_ address: String, chain: Chain) -> Bool {
        let known = knownAddresses(chain)
        if model.lookalike == nil, AddressPoisoning.lookalike(address, among: known, chain: chain) != nil { return true }
        return model.otherID == nil
            && AddressPoisoning.sameAccountOtherID(address, among: known, tagged: Self.taggedContacts(chain, session: session), chain: chain) != nil
    }

    /// Soma a lista de quem ja recebeu o historico desta rede guardado pela Atividade.
    private func addCachedRecipients(_ chain: Chain) {
        let cached = (session.metadata.activityCache?[model.wallet.id] ?? []).compactMap(\.entry).filter { $0.chainID == chain.id }
        model.historyRecipients = Array(Set(model.historyRecipients + Self.paidTo(cached)))
    }

    private static func paidTo(_ entries: [ActivityEntry]) -> [String] {
        Array(Set(entries.compactMap { entry -> String? in
            guard entry.direction == .sent, entry.status == .confirmed, !entry.suspicious else { return nil }
            return entry.counterparty
        }))
    }

    /// O que veio do QR ou do colar. O problema do link fica preso ao texto que ele
    /// deixou no campo: a validacao que roda a cada mudanca do campo nao o apaga, e
    /// qualquer edicao do dono o solta.
    private func apply(_ reading: PaymentURI.Reading) {
        var problem = reading.problem
        if problem == nil, let chain = model.chain {
            problem = PaymentURI.networkProblem(reading, chain: chain)
        }
        // O link que pede outra moeda que a da tela (USDC pedido na tela do ETH): recusado, em vez de pagar a moeda da tela ao
        // endereco que pediu outra (rodada 1 da auditoria 8).
        if problem == nil, let holding = model.holding, !PaymentLink.matches(reading.asset, asset: holding.asset) {
            problem = String(localized: "Este pedido é de outra moeda, e o envio é de \(holding.asset.symbol). Confira com quem pediu antes de enviar.")
        }
        // Link de outra rede: o endereco nem entra no campo, para uma edicao nao soltar o
        // aviso e a tela aceitar o endereco de outra rede (revisao dos baixos, B1).
        let address = problem == nil ? reading.address : ""
        model.linkProblem = problem.map { (text: address, message: $0) }
        armNEAR(address)
        model.destinationText = address
        // A tag de antes nunca fica para o destino novo, escondida ou nao (revisao da
        // auditoria 4, B-1): o campo fica com a do codigo, ou vazio.
        model.tagText = ""
        model.linkTag = nil
        model.tagCleared = false
        // O prazo do pedido vale enquanto o destino for o do link (rodada 3 da auditoria 8).
        model.linkExpiry = problem == nil ? reading.expiresAt.map { (address: address, expiresAt: $0) } : nil
        validate()
        // A tag ou o memo do link vai para o campo, nunca some (auditoria 4, B5).
        if problem == nil, let tag = reading.tag, !tag.isEmpty, let chain = model.chain, chain.destinationTag != .none,
           model.destination != nil, !model.isMuxedStellar {
            // A guarda roda aqui, e nao so no onChange do campo: com a etapa da tag, o campo opcional nem esta na tela.
            guardTag(tag)
            if !PhraseGuard.tagHasSecret(tag) {
                model.tagText = tag
                model.linkTag = tag
                model.showOptionalTag = true
            }
        }
    }

    private func validate() {
        guard let chain = model.chain else { return }
        model.destination = nil
        model.destinationProblem = nil
        model.lookalike = nil
        model.lookalikeSegment = nil
        model.lookalikeCheck = ""
        model.otherID = nil
        model.otherIDCheck = ""
        model.blindSegment = nil
        // A resposta do trecho escondido e do desafio de antes: cada validacao pede de novo.
        model.blindCheck = ""
        model.everySendCheck = false
        model.nearPending = false
        model.wholeNameMiss = false
        model.blindPossible = false
        // Pular a tag foi escolha para o destino de antes.
        model.skippedTag = false
        model.networkSuggestion = nil
        model.networkConfirmed = false
        // A consulta do destino (tag, ativacao) era do destino de antes: o Continuar consulta de novo.
        model.destinationInfo = nil
        if let link = model.linkProblem {
            if link.text == model.destinationText {
                model.destinationProblem = link.message
                return
            }
            model.linkProblem = nil
        }
        let text = model.destinationText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // A frase (ou a chave) digitada ou colada no campo do destino sai dele na hora.
        if let message = PhraseGuard.secretMessage(text, on: chain) {
            // A frase tambem nao fica na marca do nome da NEAR (revisao de seguranca, 09/11/2026).
            model.nearArmedFor = nil
            model.destinationText = ""
            model.linkProblem = (text: "", message: message)
            model.destinationProblem = message
            return
        }
        switch Address.validate(text, for: chain) {
        case .success(let destination):
            if model.wallet.accounts.contains(where: { $0.address == destination.address }) {
                model.destinationProblem = String(localized: "Este endereço é desta mesma carteira.")
                return
            }
            // O endereco de uma carteira deste iPhone em outra rede de mesmo formato (Sui, Aptos, conta
            // implicita da NEAR): parece seu, mas aqui nenhuma chave sua o controla.
            if let other = CrossNetworkSelf.network(of: destination.address, on: chain,
                                                    own: session.metadata.wallets.filter(\.signs).flatMap(\.accounts)) {
                model.destinationProblem = String(localized: "Este endereço é da sua carteira na rede \(other.name). Nesta rede ele não é seu: o que for enviado se perde.")
                return
            }
            // Uma conta deste iPhone com outra chave no controle nesta rede: o envio para ela e um deposito que quem controla a
            // outra chave leva (pedido do dono, 15/11/2026, a forma mais segura, como o Receber).
            if let owner = session.markedOwner(of: destination.address, on: chain) {
                model.destinationProblem = String(localized: "Este endereço é da carteira \(owner.name), e lá a rede mostrou outra chave no controle. O que for enviado para ele, quem controla essa chave leva.")
                return
            }
            model.destination = destination
            // A tag que esta no campo e do destino em que ela entrou (o contato tocado, o codigo lido, o que o dono digitou):
            // com OUTRO destino validado, ela sai, e a tela diz. Antes, o endereco colado por cima herdava a tag do contato,
            // e numa corretora o deposito cairia na conta de outro cliente (pentest de 07/12/2026). A tag que vem no proprio
            // endereco (X-address) entra logo abaixo.
            if model.tagOwner.settle(validated: destination.address, embedded: destination.tag.map { String($0) }, typed: text, chain: chain) {
                if !model.tagText.isEmpty, destination.tag == nil { model.tagCleared = true }
                model.tagText = ""
                model.linkTag = nil
            }
            if let tag = destination.tag { model.tagText = String(tag) }
            // Rede sem tag, ou endereco M da Stellar: nenhuma tag vai junto, mesmo uma que
            // tenha vindo de um contato ou de um codigo lido antes.
            if chain.destinationTag == .none || model.isMuxedStellar { model.tagText = ""; model.linkTag = nil }
            let sent = session.metadata.sentTo[chain.id] ?? []
            model.isFirstSend = !sent.contains(destination.address)
            let contacts = session.metadata.contacts.filter { $0.chainID == chain.id }.map(\.address)
            // So as de "Minhas carteiras": a sem copia conferida e a com a Tron em outra chave (em
            // qualquer rede) nao contam como suas, e pedem a conferencia (auditoria de 30/10/2026,
            // revisao de 01/11/2026).
            let wallets = session.metadata.wallets.filter {
                $0.signs && $0.hasBackup && $0.tronForeignControl != true && $0.foreignControl(on: chain) == nil && $0.controlChecked(on: chain)
            }.compactMap { $0.account(chain)?.address }
            let known = knownAddresses(chain)
            model.blindPossible = model.isFirstSend && !contacts.contains(destination.address) && !wallets.contains(destination.address)
            // Nome da NEAR: o desafio nasce no toque do Continuar, com o nome inteiro no campo (`continueTapped`).
            if AddressPoisoning.wholeNEARName(text, chain: chain) != nil, model.nearArmedFor != text {
                model.nearPending = true
                return
            }
            model.lookalike = AddressPoisoning.lookalike(destination.address, among: known, chain: chain)
            model.lookalikeSegment = model.lookalike.flatMap { AddressPoisoning.differingSegment(destination.address, from: $0, chain: chain) }
            // Endereco M da mesma conta de um ja usado (ou de um contato G salvo com o ID no
            // memo), com outro ID: o parecido deixa de fora, porque e a mesma conta, e o ID
            // e o que diz de quem e o deposito (B-6).
            model.otherID = AddressPoisoning.sameAccountOtherID(destination.address, among: known,
                                                                tagged: Self.taggedContacts(chain, session: session), chain: chain)
            // Sem historico da rede, o primeiro envio para endereco que nao e contato nem
            // carteira deste iPhone pede um trecho do endereco digitado, escondido: os 6 ultimos,
            // faceis de achar onde ele foi copiado (pedido do dono, 08/11/2026; antes era o meio, e
            // o dono escolheu o fim sabendo que quem troca o endereco copiado imita as pontas). Num M,
            // o fim e o do ID. Com o ID trocado, o desafio do ID basta. O parecido continua no trecho
            // onde os dois diferem, e o contato salvo, no meio.
            if model.lookalike == nil, model.otherID == nil, model.isFirstSend, model.historyUnavailable,
               !contacts.contains(destination.address), !wallets.contains(destination.address) {
                model.blindSource = text
                model.blindSegment = AddressPoisoning.tailSegment(text, chain: chain)
            }
            // "Conferir o endereco em todo envio" (Ajustes, Seguranca): sem outro desafio na tela,
            // todo envio pede os 6 ultimos caracteres, escondidos, lidos na fonte. O mesmo desafio
            // do historico ilegivel, conferido no endereco como foi colado (pedido do dono, 23/10/2026).
            // Para uma carteira deste iPhone, nao pede: o endereco vem da propria carteira (pedido
            // do dono, 30/10/2026).
            if session.confirmEveryAddressOn, model.lookalike == nil, model.otherID == nil, model.blindSegment == nil,
               !wallets.contains(destination.address),
               let tail = AddressPoisoning.tailSegment(text, chain: chain) {
                model.blindSource = text
                model.blindSegment = tail
                model.everySendCheck = true
            }
        case .failure(let problem):
            model.destinationProblem = Self.message(problem, chain: chain)
            // A sugestao so quando o colado vale na rede sugerida: a Cardano reconhece tipos que ela mesma recusa como destino.
            if case .otherNetwork(let other) = problem, case .success = Address.validate(text, for: other) {
                model.networkSuggestion = networkSuggestion(for: other)
            }
            // Um nome (com ponto) noutra rede: o aviso diz que e um nome, e nao manda copiar de novo.
            if case .malformed = problem, AddressPoisoning.nameNotAddress(text, on: chain) {
                model.destinationProblem = String(localized: "Este é um nome, não um endereço. Cole o endereço da rede \(chain.name).")
            }
        }
    }

    static func message(_ problem: Address.Problem, chain: Chain) -> String {
        switch problem {
        case .empty: return ""
        case .otherNetwork(let other):
            let name = other.family == .evm ? String(localized: "EVM (Ethereum, Base e outras)") : other.name
            return chain.id == "xrpl"
                ? String(localized: "Este é um endereço \(name). Para enviar pela rede \(chain.name), use um endereço do \(chain.name).")
                : String(localized: "Este é um endereço \(name). Para enviar pela rede \(chain.name), use um endereço da \(chain.name).")
        case .badChecksum: return String(localized: "Uma letra deste endereço não confere. Ele pode ter sido copiado pela metade ou alterado. Copie de novo, inteiro.")
        case .unsupportedType: return String(localized: "Este tipo de endereço ainda não recebe envios desta carteira.")
        case .malformed:
            return chain.id == "xrpl"
                ? String(localized: "Este endereço não é do \(chain.name). Confira se copiou inteiro.")
                : String(localized: "Este endereço não é da \(chain.name). Confira se copiou inteiro.")
        }
    }

    /// O endereco entrou inteiro (colar, QR, contato, Minhas carteiras): o desafio do nome da NEAR nasce na hora. Adiar ate o
    /// Continuar deixava o nome trocado a vista no campo, e o dono digitava de memoria o que o app mostrou, sem ler na fonte
    /// (revisao de seguranca, 09/11/2026).
    private func armNEAR(_ text: String) {
        model.nearArmedFor = text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// O Continuar do destino. Nome da NEAR: o desafio nasce aqui, e nao na digitacao; o nome inteiro e conferido aqui, e nao ao
    /// vivo (revisao de seguranca, 09/11/2026). Sem desafio, segue direto. O `continueFromDestination` confere tudo de novo.
    private func continueTapped() async {
        if model.nearPending {
            armNEAR(model.destinationText)
            validate()
            if model.challengeOnScreen { return }
        } else if model.wholeNameOnScreen, !model.lookalikeCleared {
            // Sem nada digitado (dois toques rapidos), nada a dizer: alarme falso ensina a ignorar o verdadeiro.
            model.wholeNameMiss = model.wholeNameTyped
            return
        }
        await continueFromDestination()
    }

    private func continueFromDestination() async {
        guard let chain = model.chain, let destination = model.destination else { return }
        guard let engine else {
            model.destinationProblem = SendEngineError.unsupported(chain).errorDescription
            return
        }
        model.working = true
        defer { model.working = false }
        do {
            let info = try await engine.destination(destination.address, chain: chain)
            // A consulta vale so para o destino consultado, inteiro (o X-address da XRPL e o classico da mesma conta tem o
            // mesmo endereco e tags diferentes), e so com os passos do destino ainda feitos: o campo, o colar, os contatos,
            // a rede e uma leitura tardia do historico continuam ativos durante ela (rodada 19 da revisao de seguranca, 06/11/2026).
            guard model.stage == .destination, model.chain?.id == chain.id, model.destination == destination,
                  model.historyLoaded, model.lookalikeCleared, tagProblem == nil,
                  !model.needsNetworkConfirmation || model.networkConfirmed else { return }
            model.destinationProblem = nil
            model.destinationInfo = info
            model.stage = model.needsTagStep && destination.tag == nil ? .tag : .amount
        } catch {
            // O erro e da consulta deste destino: com outro na tela, nao aparece debaixo dele.
            guard model.stage == .destination, model.chain?.id == chain.id, model.destination == destination else { return }
            model.destinationProblem = (error as? LocalizedError)?.errorDescription ?? String(localized: "Não foi possível consultar o destino agora.")
        }
    }

    // MARK: E3 Tag

    /// Tag, memo ou comentario quando a rede tem e o destino nao exige: o campo ja vem
    /// aberto, com o nome que a rede e as exchanges usam (pedido do dono, 14/10/2026).
    /// Quando o destino exige, a etapa propria cuida.
    @ViewBuilder
    private var optionalTag: some View {
        if model.isMuxedStellar {
            Text("Endereço M: o ID de quem recebe já vai dentro dele, sem memo.")
                .typeStyle(.note).foregroundStyle(Palette.inkSoft).padding(.top, Space.md)
                .fixedSize(horizontal: false, vertical: true)
        } else if let chain = model.chain, chain.destinationTag != .none, !model.needsTagStep {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: 6) {
                    Text(tagTitle).typeStyle(.row).foregroundStyle(Palette.ink)
                    Text("opcional").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                }
                Text(tagExplanation).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                TextField("", text: $model.tagText, prompt: Text(tagPlaceholder).foregroundColor(Palette.inkDead))
                    .font(TypeStyle.mono.font).foregroundStyle(Palette.ink)
                    .keyboardType(chain.destinationTag == .xrplTag ? .numberPad : .asciiCapable)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .padding(.horizontal, Space.md).frame(height: Height.field)
                    .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
                        .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1)))
                    .accessibilityIdentifier("tag-opcional")
                    .onChange(of: model.tagText) { _, new in guardTag(new) }
                if let problem = tagProblem {
                    Text(problem).typeStyle(.note).foregroundStyle(Palette.down).fixedSize(horizontal: false, vertical: true)
                }
                if let notice = model.tagNotice {
                    Text(notice).typeStyle(.note).foregroundStyle(Palette.down).fixedSize(horizontal: false, vertical: true)
                }
                if model.tagCleared, model.tagText.isEmpty { tagClearedNote }
                if let linkTag = model.linkTag, linkTag == model.tagText {
                    Text("Veio do código que você leu. Confira com quem pediu.")
                        .typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, Space.lg)
        }
    }

    /// A tag, o memo ou o comentario do destino de antes saiu do campo quando o endereco mudou.
    private var tagClearedNote: some View {
        Text(TagOwner.clearedNote(model.chain?.destinationTag ?? .none))
            .typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("tag-apagada")
    }

    /// O nome como a exchange mostra, para o dono achar o mesmo campo dos dois lados.
    private var tagTitle: String {
        switch model.chain?.destinationTag {
        case .stellarMemo: return String(localized: "Memo (MEMO)")
        case .tonComment: return String(localized: "Comentário (Memo)")
        default: return String(localized: "Tag de destino (Destination Tag)")
        }
    }

    private var tagExplanation: String {
        let exchange = String(localized: "Exchanges pedem para saber de quem é o depósito. Se quem pediu o envio deu")
        switch model.chain?.destinationTag {
        case .stellarMemo: return String(localized: "\(exchange) um memo, cole aqui exatamente igual. Para uma carteira pessoal, deixe vazio.")
        case .tonComment: return String(localized: "\(exchange) um comentário ou memo, cole aqui exatamente igual. Para uma carteira pessoal, deixe vazio.")
        default: return String(localized: "\(exchange) uma tag (um número), cole aqui. Sem ela, a exchange pode não achar o depósito. Para uma carteira pessoal, deixe vazio.")
        }
    }

    private var tagPlaceholder: String {
        model.chain?.destinationTag == .xrplTag ? "Ex.: 123456789" : String(localized: "Cole aqui, se tiver")
    }

    private var tagKind: PlanWarningText.TagKind {
        switch model.chain?.destinationTag {
        case .stellarMemo: return .memo
        case .tonComment: return .comment
        default: return .tag
        }
    }

    /// As frases da etapa da tag, inteiras para cada tipo: o nome muda o genero e a ordem
    /// da frase em cada idioma.
    private func tagText(required: Bool, exchange: String?) -> (title: String, body: String, placeholder: String, skip: String) {
        let title: String
        if required {
            switch tagKind {
            case .tag: title = String(localized: "Esta conta exige tag de destino")
            case .memo: title = String(localized: "Esta conta exige memo")
            case .comment: title = String(localized: "Esta conta exige comentário")
            }
        } else {
            title = exchange.map { String(localized: "Este endereço é da \($0)") } ?? String(localized: "Este endereço é de uma exchange")
        }
        switch tagKind {
        case .tag:
            return (title,
                    required ? String(localized: "A exchange usa a tag de destino para saber que este envio é seu. Copie da tela de depósito da exchange, a mesma onde está o endereço.")
                        : String(localized: "Exchanges quase sempre pedem tag de destino. Sem ela, o valor chega na exchange mas não na sua conta, e recuperar leva semanas de suporte."),
                    String(localized: "Tag de destino"), String(localized: "A exchange não pediu tag de destino"))
        case .memo:
            return (title,
                    required ? String(localized: "A exchange usa o memo para saber que este envio é seu. Copie da tela de depósito da exchange, a mesma onde está o endereço.")
                        : String(localized: "Exchanges quase sempre pedem memo. Sem ele, o valor chega na exchange mas não na sua conta, e recuperar leva semanas de suporte."),
                    String(localized: "Memo"), String(localized: "A exchange não pediu memo"))
        case .comment:
            return (title,
                    required ? String(localized: "A exchange usa o comentário para saber que este envio é seu. Copie da tela de depósito da exchange, a mesma onde está o endereço.")
                        : String(localized: "Exchanges quase sempre pedem comentário. Sem ele, o valor chega na exchange mas não na sua conta, e recuperar leva semanas de suporte."),
                    String(localized: "Comentário"), String(localized: "A exchange não pediu comentário"))
        }
    }

    private var tagStage: some View {
        let exchange = KnownExchanges.name(for: model.destination?.address ?? "")
        let required = model.destinationInfo?.requiresTag == true
        let words = tagText(required: required, exchange: exchange)
        return VStack(alignment: .leading, spacing: 0) {
            Text(words.title)
                .typeStyle(.title).foregroundStyle(Palette.ink).fixedSize(horizontal: false, vertical: true)
            Text(words.body)
                .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.sm).fixedSize(horizontal: false, vertical: true)
            TextField("", text: $model.tagText, prompt: Text(words.placeholder).foregroundColor(Palette.inkDead))
                .font(TypeStyle.mono.font).foregroundStyle(Palette.ink)
                .keyboardType(model.chain?.destinationTag == .xrplTag ? .numberPad : .asciiCapable)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .padding(.horizontal, Space.md).frame(height: 56)
                .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body)
                    .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edgeStrong, lineWidth: 1)))
                .padding(.top, Space.lg)
                .onChange(of: model.tagText) { _, new in guardTag(new) }
                // A tag que ja veio preenchida (do link ou do contato) nao passa pelo onChange.
                .onAppear { guardTag(model.tagText) }
            if let problem = tagProblem {
                Text(problem).typeStyle(.note).foregroundStyle(Palette.down).padding(.top, Space.xs)
            }
            if let notice = model.tagNotice {
                Text(notice).typeStyle(.note).foregroundStyle(Palette.down).padding(.top, Space.xs).fixedSize(horizontal: false, vertical: true)
            }
            if model.tagCleared, model.tagText.isEmpty { tagClearedNote.padding(.top, Space.xs) }
            Spacer()
            PrimaryButton(title: String(localized: "Continuar"), enabled: !model.tagText.isEmpty && tagProblem == nil) {
                model.skippedTag = false
                model.stage = .amount
            }
            if !required {
                SecondaryButton(title: words.skip) {
                    model.skippedTag = true
                    model.tagText = ""
                    model.stage = .amount
                }
                .padding(.top, Space.sm)
            }
        }
    }

    /// A frase ou a chave na tag, no memo ou no comentario sai do campo na hora: o comentario da TON vai a rede ja na estimativa
    /// da taxa e, enviado, fica publico para sempre (revisao de seguranca, 09/11/2026).
    private func guardTag(_ text: String) {
        if PhraseGuard.tagHasSecret(text) {
            model.tagText = ""
            model.tagNotice = PhraseGuard.tagMessage
        } else if !text.isEmpty {
            model.tagNotice = nil
            model.tagCleared = false
        }
    }

    private var tagProblem: String? {
        guard !model.tagText.isEmpty, let chain = model.chain else { return nil }
        switch chain.destinationTag {
        case .xrplTag:
            return UInt32(model.tagText) == nil ? String(localized: "A tag é um número de 0 a 4.294.967.295. Confira na exchange.") : nil
        case .stellarMemo:
            return model.tagText.utf8.count > 28 && UInt64(model.tagText) == nil ? String(localized: "O memo cabe até 28 caracteres.") : nil
        default:
            return nil
        }
    }

    // MARK: E4 Valor

    private var amountStage: some View {
        let holding = model.holding!
        // So mostra (nada aqui decide pelo preco; a voz le `firmPrice`): a ultima conhecida, com a hora quando e de mais de
        // 20 minutos, como a linha da Carteira (pentest de 15/12/2026, D6).
        let displayed = portfolio.displayedQuote(holding.asset)
        let price = displayed?.quote.price
        let fiat = model.amount.map { Fmt.double($0, decimals: holding.asset.decimals) * (price ?? 0) }
        // Antes da consulta do motor, o saldo menos a reserva da rede: a reserva nao sai.
        let limit = model.spendable?.amount ?? portfolio.available(holding)
        // Falta a moeda que paga a taxa (`Spendable.feeShortfall`): o disponivel e o saldo de verdade, e nada sai ate ela chegar.
        // O campo, o Max e o deslizante ficam desligados: digitar um valor que nao pode sair so confundia (pedido do dono, 07/12/2026).
        let shortfall = model.spendable?.feeShortfall
        let over = shortfall == nil && (model.amount.map { $0 > limit } ?? false)
        return VStack(alignment: .leading, spacing: 0) {
            header
            // Com o separador de milhar da regiao enquanto digita (pedido do dono, 23/10/2026): o
            // campo mostra "10.000.000" e o pedido guarda so os algarismos e o decimal.
            // A regra do campo e a dos campos da troca e do Android (`TradeAmountInput`): o ponto e a virgula tocados sao o
            // decimal da regiao (antes "1", ".", "5" no teclado fisico virava 15 no Brasil), e o colado vai ao leitor.
            let raw = model.sendAll ? Fmt.plainDecimal(model.spendable?.amount ?? limit, decimals: holding.asset.decimals) : model.amountText
            let shown = TradeAmountInput.shown(raw)
            // O texto que o leitor recusa (colado num formato que nao e o da regiao): em vermelho, como no Android.
            let unreadable = !model.sendAll && !model.amountText.isEmpty && model.amount == nil
            HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                TextField("0", text: Binding(get: { shown }, set: {
                    model.sendAll = false
                    model.amountText = TradeAmountInput.edited($0, from: raw, grouped: true)
                }))
                    .font(.system(size: Self.amountFontSize(shown), weight: .bold).monospacedDigit())
                    .foregroundStyle(over || unreadable ? Palette.down : Palette.ink)
                    .keyboardType(.decimalPad)
                    .focused($amountFocused)
                    // Enquanto a revisao espera o historico e monta o plano, o valor fica o do toque: as ordens abertas
                    // ja foram conferidas com ele, e o plano e comparado com ele (rodada 19 da revisao de seguranca).
                    .disabled(model.working || shortfall != nil)
                    .fixedSize()
                Text(holding.asset.symbol).typeStyle(.heading).foregroundStyle(Palette.inkSoft).lineLimit(1)
            }
            .padding(.top, Space.xl)
            if let fiat, price != nil {
                Text("≈ \(Fmt.fiat(fiat, session.currency))").typeStyle(.body).foregroundStyle(Palette.inkSoft)
                if let since = displayed?.staleSince {
                    Text("Mostrando os preços de \(Fmt.stamp(since)).").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                }
            }
            HStack {
                Text("Disponível \(Fmt.crypto(limit, decimals: holding.asset.decimals, symbol: holding.asset.symbol, style: .full))")
                    .typeStyle(.note).foregroundStyle(over ? Palette.down : Palette.inkSoft)
                Spacer()
                Button {
                    model.sendAll = true
                    amountFocused = false
                    // Sem a conta do motor ainda (ou ela falhou): pede de novo.
                    if model.spendable == nil { Task { await loadSpendable() } }
                } label: {
                    Text("Máx").typeStyle(.label).foregroundStyle(Palette.ink)
                        .padding(.horizontal, Space.sm).frame(height: 28)
                        .background(Capsule(style: .continuous).fill(Palette.rail))
                }
                .disabled(model.working || shortfall != nil)
                .opacity(shortfall == nil ? 1 : 0.4)
            }
            .padding(.top, Space.lg)
            amountSlider(limit: limit, decimals: holding.asset.decimals)
                .disabled(shortfall != nil)
                .opacity(shortfall == nil ? 1 : 0.4)
            if !model.locked.isZero {
                Button { model.showingLockedOrders = true } label: {
                    HStack(spacing: Space.xxs) {
                        Text("\(Fmt.crypto(min(model.locked, limit), decimals: holding.asset.decimals, symbol: holding.asset.symbol)) em ordens de venda abertas")
                            .typeStyle(.note).foregroundStyle(lockedOver ? Palette.caution : Palette.inkSoft)
                        Image(systemName: "chevron.forward").font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                    }
                }
                .buttonStyle(.plain)
                .padding(.top, Space.sm)
                .accessibilityIdentifier("envio-ordens-abertas")
            }
            if model.ordersUnread {
                Text("As ordens abertas não foram lidas: o que está reservado em ordens de venda não foi lido, e o disponível pode ser menor que o mostrado.")
                    .typeStyle(.note).foregroundStyle(Palette.caution).padding(.top, Space.xs)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("envio-reservado-nao-lido")
            } else if model.reservedUnread {
                Text("A 1inch não respondeu: o que está reservado em ordens de venda não foi lido, e o disponível pode ser menor que o mostrado.")
                    .typeStyle(.note).foregroundStyle(Palette.caution).padding(.top, Space.xs)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("envio-reservado-nao-lido")
            }
            if let note = model.spendable?.reserveNote {
                Text(note).typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.xs).fixedSize(horizontal: false, vertical: true)
            }
            if let note = model.spendable?.feeNote {
                Text(note).typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.xxs)
            }
            if let shortfall {
                // No lugar da nota pequena da taxa: o aviso claro de que falta a moeda dela.
                Banner(kind: .caution, title: shortfall.title, message: shortfall.message)
                    .padding(.top, Space.md)
                    .accessibilityIdentifier("envio-falta-taxa")
            }
            if let minimum = model.destinationInfo?.activationMinimum, let chain = model.chain {
                let minimumText = Fmt.crypto(minimum, decimals: holding.asset.decimals, symbol: holding.asset.symbol)
                Text(chain.id == "xrpl"
                     ? String(localized: "Esta conta ainda não existe no \(chain.name). Para ativá-la, o primeiro envio precisa ser de \(minimumText) ou mais.")
                     : String(localized: "Esta conta ainda não existe na \(chain.name). Para ativá-la, o primeiro envio precisa ser de \(minimumText) ou mais."))
                    .typeStyle(.note).foregroundStyle(Palette.caution).padding(.top, Space.sm).fixedSize(horizontal: false, vertical: true)
            }
            // c-218: a troca anterior desta conta sem resposta da rede nao segura o envio (so o envio sem resposta segura); um aviso
            // em cautela, que nao desliga nada. Some quando o registro sai (a poda da Atividade, da troca ou do proprio envio).
            if let chain = model.chain, let account = model.account {
                TimelineView(.periodic(from: .now, by: 20)) { context in
                    if let warning = UnsureSendLedger.warning(session, wallet: model.wallet.id, chain: chain, address: account.address,
                                                              action: .send, now: context.date) {
                        Banner(kind: .neutral, title: warning).flatStyle().padding(.top, Space.md)
                            .accessibilityIdentifier("envio-aviso-troca-sem-resposta")
                    }
                    // c-221 (L2): a troca antiga sem prazo que a fila tirou e que ainda pode executar; em cautela, nunca bloqueia.
                    if let warning = NonceQueue.stuckSwapWarning(session, wallet: model.wallet.id, chain: chain, address: account.address, now: context.date) {
                        Banner(kind: .neutral, title: warning).flatStyle().padding(.top, Space.md)
                            .accessibilityIdentifier("envio-aviso-troca-presa")
                    }
                }
            }
            if let error = model.error {
                Banner(kind: .failure, title: error).padding(.top, Space.md)
            }
            Spacer()
            if model.checkingHistory {
                Text("Conferindo o histórico da rede").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    .frame(maxWidth: .infinity).padding(.bottom, Space.xs)
            }
            if model.checkingQueue {
                Text(verbatim: NonceQueue.checkingText).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    .frame(maxWidth: .infinity).padding(.bottom, Space.xs)
                    .accessibilityIdentifier("envio-conferindo-fila")
            }
            PrimaryButton(title: shortfall?.title ?? (over ? String(localized: "Saldo insuficiente") : String(localized: "Revisar")),
                          enabled: shortfall == nil && (model.amount.map { !$0.isZero } ?? false) && !over, loading: model.working) {
                // Parte do valor esta numa ordem de venda: antes, a tela de liberar.
                if lockedOver { model.showingLockedOrders = true } else { Task { await review() } }
            }
            if let shortfall {
                // O Receber ja na moeda da taxa desta rede; ao fechar, o disponivel e lido de novo.
                Button { receivingFee = true } label: {
                    Text(verbatim: shortfall.receiveTitle).typeStyle(.action).frame(maxWidth: .infinity).frame(height: Height.secondary)
                }
                .buttonStyle(SecondaryStyle())
                .padding(.top, Space.sm)
                .accessibilityIdentifier("envio-receber-taxa")
            }
        }
        // Tocar fora do campo fecha o teclado numerico, que nao tem tecla de fechar; e o OK
        // em cima dele faz o mesmo (pedido do dono, 16/10/2026).
        .contentShape(Rectangle())
        .onTapGesture { amountFocused = false }
        // A tela do valor ja abre com o campo escolhido e o teclado em cima (pedido do dono, 07/12/2026), como no Android.
        // Um instante depois da transicao: o foco pedido no meio dela se perde. Com tudo ja escolhido ("Enviar tudo") ou a
        // revisao em andamento, o teclado nao sobe sozinho.
        .task {
            try? await Task.sleep(for: .milliseconds(350))
            // Sem a moeda da taxa, o teclado nao sobe: nao ha valor a digitar.
            if !model.working, !model.sendAll, model.amountText.isEmpty, model.spendable?.feeShortfall == nil { amountFocused = true }
        }
        // A falta da taxa chegou com o teclado ja aberto (a leitura da rede demora mais que a abertura da tela): ele desce, e
        // o "Enviar tudo" sai. Enquanto ela durar, o disponivel e lido de novo de tempos em tempos: quando a moeda da taxa
        // chega com a tela aberta, o aviso some sozinho.
        // So com o app na frente (a tarefa recomeca na volta, com uma leitura na hora), e mais devagar depois de 2 minutos: a
        // tela esquecida aberta nao fica perguntando o saldo a rede a cada 15 s.
        .task(id: FeeWait(waiting: shortfall != nil, active: scenePhase == .active)) {
            guard shortfall != nil else { return }
            amountFocused = false
            model.sendAll = false
            guard scenePhase == .active else { return }
            let started = ContinuousClock.now
            await refreshSpendable()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(ContinuousClock.now - started < .seconds(120) ? 15 : 30))
                if Task.isCancelled || model.working { continue }
                await refreshSpendable()
            }
        }
        .sheet(isPresented: $receivingFee, onDismiss: { Task { await refreshSpendable() } }) {
            ReceiveSheet(preselected: model.chain.map { .native($0) })
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(String(localized: "OK")) { amountFocused = false }
                    .foregroundStyle(Palette.ink)
            }
        }
        .onAppear { model.availableFallback = limit }
        .onChange(of: limit) { _, value in model.availableFallback = value }
        .task {
            await loadSpendable()
            #if DEBUG
            if ["envio-revisao", "envio-revisao-near"].contains(DebugDemo.screen) { await review() }
            #endif
        }
        // Auditoria 4 de 17/12/2026: lidas de novo tambem quando o ativo muda (antes, so com a rede).
        .task(id: SellingKey(chain: model.chain?.id, asset: model.holding?.asset.id)) { await loadSellingOrders() }
        // O aviso da transacao anterior na tela: a conferencia segue sozinha e o aviso some quando a conta solta, sem o dono
        // sair e voltar (08/12/2026).
        .task(id: model.queueBlocked) { await watchQueue() }
        // c-214: o aviso do envio ou da troca sem resposta, do mesmo jeito: o texto diz quanto falta e some quando a rede prova
        // que a transacao nao entra mais (ou confirma), sem o dono sair da tela.
        .task(id: model.unsureBlocked) { await watchUnsureBlock() }
        // c-221 (L2): a marca da troca antiga presa sai quando o hash dela aparece minerado.
        .task(id: "\(model.chain?.id ?? "")|\(model.account?.address ?? "")") {
            if let chain = model.chain, let account = model.account,
               NonceQueue.stuckSwapWarning(session, wallet: model.wallet.id, chain: chain, address: account.address) != nil {
                await NonceQueue.settleStuckSwaps(session, wallet: model.wallet.id, chain: chain, address: account.address)
            }
        }
        .sheet(isPresented: $model.showingLockedOrders) {
            LockedOrdersSheet(model: model, limit: limit) { await loadSellingOrders() }
        }
    }

    /// O valor pedido passa do que esta livre das ordens de venda abertas.
    private var lockedOver: Bool {
        guard !model.locked.isZero, let amount = model.amount, let holding = model.holding else { return false }
        let limit = model.spendable?.amount ?? portfolio.available(holding)
        return amount > (limit.subtractingReportingUnderflow(model.locked) ?? BigUInt())
    }

    /// As ordens limite abertas que vendem este ativo, lidas da rede para esta conta (a
    /// lista da aba Trocar pode ser de outra carteira ou ainda nao ter sido lida).
    private func loadSellingOrders() async {
        #if DEBUG
        if DebugDemo.screen == "envio-preso" { return }
        #endif
        // Auditoria 4 de 17/12/2026: outra rede, outro ativo ou outra carteira: o que foi lido antes nao vale para esta.
        let key = model.chain.flatMap { chain in model.holding.map { "\(session.selectedWallet?.id.uuidString ?? "")|\(chain.id)|\($0.asset.id.lowercased())" } }
        if model.sellingOrdersKey != key {
            model.sellingOrders = []
            model.reservedUnread = false
            model.ordersUnread = false
            model.sellingOrdersKey = nil
        }
        guard let chain = model.chain, let account = model.account, let holding = model.holding, let wallet = session.selectedWallet,
              let engine = TradeEngines.engine(for: chain), engine.supportsLimitOrders else { return }
        // Com os registros locais da 1inch e os das gemeas, como a lista de ordens (pentest final de 07/12/2026, o mesmo do
        // Android): sem eles, a ordem da 1inch que a API nao lista ficava fora do reservado. So leitura: nada e gravado aqui.
        let twins = DualLimitTwinStore.twins(wallet: wallet.id, chain: chain, session: session)
        let records = DualLimitTwinStore.oneInchRecords(wallet: wallet.id, chain: chain, session: session)
        // A 1inch so na conta que ja a usou nesta rede (pentest de 29/11/2026), como a lista da troca.
        guard let read = try? await engine.openOrders(account: account, includeOneInch: wallet.usesOneInch(on: chain), twins: twins,
                                                      oneInchRecords: records) else {
            // Auditoria 4 de 17/12/2026: a leitura inteira falhou. Com uma leitura certa desta carteira, rede e ativo guardada,
            // ela fica; sem nenhuma, a tela diz que o reservado nao foi lido (antes ficava zero, calado).
            guard model.chain?.id == chain.id, model.holding?.asset.id == holding.asset.id, model.sellingOrdersKey != key else { return }
            model.ordersUnread = true
            return
        }
        var orders = read.orders
        var unread = false
        // A lista da 1inch nao veio (ou nao veio inteira): as ordens dela assinadas fora deste aparelho faltam. Ficam as da 1inch
        // que a lista desta carteira tinha e nao vieram agora, menos as que a rede deu por encerradas, como na tela de ordens;
        // sem lista nenhuma conhecida, o reservado nao e lido e a tela diz isso (pedido de 17/12/2026).
        if read.oneInchListFailed {
            let present = Set(orders.map { $0.id.lowercased() })
            let closed = Set(read.oneInchClosed.map { $0.lowercased() })
            orders += OpenOrdersBook.shared.orders(for: wallet.id).filter { kept in
                kept.chain.id == chain.id && kept.venue == .oneInch && !present.contains(kept.id.lowercased())
                    && !closed.contains(kept.id.lowercased())
            }
            unread = wallet.usesOneInch(on: chain) && OpenOrdersBook.shared.oneInchNeverListed(wallet.id, chainID: chain.id)
        }
        guard model.chain?.id == chain.id, model.holding?.asset.id == holding.asset.id else { return }
        model.reservedUnread = unread
        model.ordersUnread = false
        model.sellingOrdersKey = key
        let id = holding.asset.id.lowercased()
        // So as que ainda podem vender. A gemea ja executada sem resto, ou a linha sintetica da execucao, nao reserva nada; a da
        // CoW executada so em parte e ainda no livro reserva o resto (`SignedOrders.finishedTwin`, pentest de 15/12/2026, D2).
        model.sellingOrders = orders.filter { $0.sellAssetID.lowercased() == id && $0.chain.id == chain.id && !SignedOrders.finishedTwin($0) }
    }

    /// O numero grande encolhe com a quantidade de algarismos: um saldo de bilhoes com
    /// 9 casas cabe na tela, e o slider embaixo nao muda de largura enquanto arrasta.
    static func amountFontSize(_ text: String) -> CGFloat {
        let count = max(text.count, 1)
        return count <= 11 ? 40 : max(18, 40 * 11 / CGFloat(count))
    }

    /// Para baixo, com 6 algarismos que contam: o slider nao enche o campo de casas.
    static func roundDown(_ value: BigUInt, significant: Int = 6) -> BigUInt {
        let digits = value.decimalString.count
        guard digits > significant else { return value }
        let factor = BigUInt.power(of: 10, digits - significant)
        return value / factor * factor
    }

    private func request(amount: BigUInt, sendAll: Bool) -> SendRequest? {
        guard let holding = model.holding, let chain = model.chain, let account = model.account, let destination = model.destination else { return nil }
        return SendRequest(
            walletID: model.wallet.id, chain: chain, asset: holding.asset, account: account,
            destination: destination.address, tag: model.tagText.isEmpty ? nil : model.tagText,
            amount: amount, sendAll: sendAll, feeLevel: model.feeLevel, utxoUsage: model.wallet.utxoUsage[chain.id],
            knownAddresses: session.metadata.sentTo[chain.id] ?? [],
            // So para o parecido do motor: na familia EVM, o que o dono conhece em todas as redes EVM (o primeiro envio
            // continua com a lista desta rede).
            lookalikeAddresses: chain.family == .evm ? knownAddresses(chain) : [],
            nonceQueue: NonceQueue.queue(session, wallet: model.wallet.id, chain: chain, address: account.address),
            // Redes UTXO: as moedas de um envio que a rede disse nao conhecer entram de novo (rodada da revisao de seguranca de 19/11/2026).
            unsureCoins: UnsureSends.coinsToSpend(in: session.metadata.unsureSends ?? [], wallet: model.wallet.id, chainID: chain.id,
                                                  address: account.address),
            signingWindow: sendSigningWindow(model.wallet)
        )
    }

    /// Uma transacao anterior desta conta que a rede ainda nao viu, ou com o mesmo ativo e ainda sem
    /// confirmar: o plano pularia o nonce dela, ou leria o saldo de antes dela, e o segundo envio
    /// reverteria cobrando a taxa (auditoria de 03/11/2026). Ler depois do `prune`. Mostra o motivo e
    /// devolve true.
    private func sellsInFlight(chain: Chain, address: String) -> Bool {
        if let reason = NonceQueue.blockedReason(session, wallet: model.wallet.id, chain: chain, address: address, asset: model.holding?.asset) {
            model.error = reason
            return true
        }
        // Fora da EVM, o envio desta conta que ficou sem resposta da rede (`UnsureSendLedger`): outro por cima dele poderia
        // pagar duas vezes (pentest de 17/11/2026). c-214: a tela confere sozinha (`watchUnsureBlock`). c-218: so o envio sem
        // resposta segura; a troca sem resposta e so o aviso da tela.
        guard let reason = UnsureSendLedger.blockedReason(session, wallet: model.wallet.id, chain: chain, address: address) else { return false }
        model.error = reason
        model.unsureBlocked = true
        return true
    }

    /// c-214: com o aviso do envio ou da troca sem resposta na tela, confere de novo no ritmo da fila (`QueueWatchPace`: 10 s
    /// nos dois primeiros minutos, 30 s depois), troca o texto pelo de agora (quanto falta) e o apaga quando a conta solta.
    /// Para ao sair da tela do valor, quando outro aviso entra no lugar, e nao corre junto com uma revisao em andamento.
    private func watchUnsureBlock() async {
        guard model.unsureBlocked else { return }
        let started = ContinuousClock.now
        while !Task.isCancelled, model.unsureBlocked {
            let elapsed = ContinuousClock.now - started
            // c-215: a tela esquecida aberta para de perguntar depois de uma hora (como no Android); o aviso fica, e o proximo
            // "Continuar" confere de novo.
            guard elapsed < .seconds(UnsureBlockText.watchLimit) else {
                model.unsureBlocked = false
                return
            }
            try? await Task.sleep(for: .seconds(QueueWatchPace.seconds(elapsed: TimeInterval(elapsed.components.seconds))))
            guard !Task.isCancelled else { return }
            guard model.stage == .amount, let chain = model.chain, let account = model.account else {
                model.unsureBlocked = false
                return
            }
            if model.working || scenePhase != .active { continue }
            await UnsureSendLedger.prune(session, wallet: model.wallet.id, chain: chain, address: account.address)
            guard !Task.isCancelled else { return }
            guard model.stage == .amount, model.chain?.id == chain.id, model.account?.address == account.address else {
                model.unsureBlocked = false
                return
            }
            // Outro aviso no lugar (o dono mexeu, outro erro): a conferencia para, e o aviso dela nao volta.
            guard let shown = model.error, UnsureBlockText.isBlockText(shown) else {
                model.unsureBlocked = false
                return
            }
            if let now = UnsureSendLedger.blockedReason(session, wallet: model.wallet.id, chain: chain, address: account.address) {
                if now != shown { model.error = now }
            } else {
                model.error = nil
                model.unsureBlocked = false
            }
        }
    }

    /// A espera da moeda da taxa: com a falta na tela e o app na frente.
    /// A rede e o ativo da leitura das ordens de venda abertas (`loadSellingOrders`).
    private struct SellingKey: Equatable {
        let chain: String?
        let asset: String?
    }

    private struct FeeWait: Equatable {
        let waiting: Bool
        let active: Bool
    }

    /// Quanto a revisao espera a transacao anterior confirmar antes de mostrar o aviso, e de quanto em quanto confere.
    private static let queueWait: Duration = .seconds(60)
    private static let queuePoll: Duration = .seconds(5)

    private func queueReason(chain: Chain, address: String) -> String? {
        NonceQueue.blockedReason(session, wallet: model.wallet.id, chain: chain, address: address, asset: model.holding?.asset)
    }

    /// O pedido que a tela mostra agora (`SendReviewRequest`).
    private var shownRequest: SendReviewRequest {
        SendReviewRequest(destination: model.destination?.address, assetID: model.holding?.asset.id, chainID: model.chain?.id,
                          amountText: model.amountText, sendAll: model.sendAll)
    }

    /// true: a fila de nonces nao segura (ou soltou durante a espera). false: segue segurando depois de um minuto; o aviso
    /// vai para a tela e `watchQueue` continua conferindo. Chamar depois do `prune`. `asked`: o pedido de quando o Continuar
    /// foi tocado; mudou durante a espera, a conferencia para (false, sem aviso).
    private func queueFreed(chain: Chain, address: String, asked: SendReviewRequest) async -> Bool {
        guard queueReason(chain: chain, address: address) != nil else {
            model.queueBlocked = false
            return true
        }
        model.checkingQueue = true
        defer { model.checkingQueue = false }
        let deadline = ContinuousClock.now + Self.queueWait
        while ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: Self.queuePoll)
            guard model.stage == .amount, shownRequest == asked, !Task.isCancelled else { return false }
            await NonceQueue.prune(session, wallet: model.wallet.id, chain: chain, address: address)
            guard model.stage == .amount, shownRequest == asked, !Task.isCancelled else { return false }
            if queueReason(chain: chain, address: address) == nil {
                model.queueBlocked = false
                return true
            }
        }
        guard let reason = queueReason(chain: chain, address: address) else { return true }
        model.error = reason
        model.queueBlocked = true
        return false
    }

    /// Com o aviso da fila na tela: confere de novo a cada 10 s nos dois primeiros minutos e a cada 30 s depois
    /// (`QueueWatchPace`), e apaga o aviso quando a conta solta. Para ao sair da tela do valor (a tarefa e da tela) e nao
    /// corre junto com uma revisao em andamento.
    private func watchQueue() async {
        guard model.queueBlocked else { return }
        let started = ContinuousClock.now
        while !Task.isCancelled, model.queueBlocked {
            let elapsed = ContinuousClock.now - started
            try? await Task.sleep(for: .seconds(QueueWatchPace.seconds(elapsed: TimeInterval(elapsed.components.seconds))))
            guard !Task.isCancelled, model.stage == .amount, let chain = model.chain, let account = model.account else { return }
            if model.working || scenePhase != .active { continue }
            let shown = queueReason(chain: chain, address: account.address)
            await NonceQueue.prune(session, wallet: model.wallet.id, chain: chain, address: account.address)
            guard !Task.isCancelled else { return }
            if queueReason(chain: chain, address: account.address) == nil {
                // So apaga o aviso que e o da fila: outro erro que tenha entrado no lugar fica.
                if model.error == shown { model.error = nil }
                model.queueBlocked = false
            }
        }
    }

    private func loadSpendable() async {
        guard let engine, let holding = model.holding, let probe = request(amount: holding.amount, sendAll: true) else { return }
        model.spendable = try? await engine.spendable(probe)
    }

    /// O disponivel lido de novo com a tela aberta (a volta do Receber, a espera da moeda da taxa). Uma leitura que falha nao
    /// apaga a anterior: o aviso da falta da taxa nao pisca, e o botao nao acende sem a rede ter dito que da para enviar. So
    /// vale para o mesmo destino e a mesma moeda de quando a leitura comecou.
    private func refreshSpendable() async {
        guard let engine, let holding = model.holding, let probe = request(amount: holding.amount, sendAll: true) else { return }
        guard let fresh = try? await engine.spendable(probe) else { return }
        guard model.stage == .amount, model.holding?.asset.id == holding.asset.id, model.destination?.address == probe.destination else { return }
        model.spendable = fresh
    }

    private func review() async {
        guard let engine, model.amount != nil, let chain = model.chain, let account = model.account else { return }
        model.working = true
        model.error = nil
        defer { model.working = false }
        // A fila de nonces sem o que a rede ja confirmou, antes de entrar no pedido.
        // O pedido de quando o Continuar foi tocado: a conferencia automatica de baixo espera ate um minuto, e so segue para
        // a revisao se a tela ainda mostrar o mesmo destino, ativo, rede e valor (B12).
        let asked = shownRequest
        await NonceQueue.prune(session, wallet: model.wallet.id, chain: chain, address: account.address)
        await UnsureSendLedger.prune(session, wallet: model.wallet.id, chain: chain, address: account.address)
        // A fila ainda segura: a transacao anterior costuma confirmar em segundos. A tela confere sozinha por ate um minuto
        // antes de mostrar o aviso de espera.
        guard await queueFreed(chain: chain, address: account.address, asked: asked) else { return }
        guard model.stage == .amount, shownRequest == asked else { return }
        guard !sellsInFlight(chain: chain, address: account.address) else { return }
        // A leitura do historico ainda corre: a revisao espera por ela (o Continuar so esperou o prazo), para um parecido
        // achado tarde aparecer antes da assinatura, e nao depois (revisao de seguranca de 06/11/2026). Quase sempre ela
        // ja terminou enquanto o valor era digitado.
        let target = model.destination?.address
        if !model.historySettled {
            model.checkingHistory = true
            let deadline = (model.historyStartedAt ?? .now) + Self.historyReviewWait
            while !model.historySettled, ContinuousClock.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
            }
            model.checkingHistory = false
        }
        // Durante a espera, o destino pode ter mudado (o voltar, outra rede): a revisao e a do destino de antes, e para.
        guard model.stage == .amount, model.chain?.id == chain.id, model.destination?.address == target else { return }
        guard model.historyLoaded, model.lookalikeCleared, model.destinationStepsDone else {
            model.stage = .destination
            return
        }
        // Falta a moeda da taxa: nada vai a revisao (o botao ja esta desligado, e o motor recusaria o plano).
        guard model.spendable?.feeShortfall == nil else { return }
        // O valor de agora, e nao o de antes da espera: o dono pode ter mexido nele.
        guard let amount = model.amount, !amount.isZero else { return }
        guard let request = request(amount: amount, sendAll: model.sendAll) else { return }
        do {
            let plan = try await engine.plan(request)
            // O plano demora: o destino tem de ser o mesmo de quando a revisao comecou. Antes do alarme de baixo, que so vale
            // para o destino que a revisao montou: mexer na tela no meio nao e adulteracao.
            guard model.stage == .amount, model.chain?.id == chain.id, model.destination?.address == target else { return }
            guard planMatches(plan) else {
                model.plan = nil
                model.error = String(localized: "O envio montado não confere com o destino digitado. Nada foi assinado.")
                return
            }
            model.plan = plan
            model.irreversibleAcknowledged = false
            model.reviewChanged = false
            model.stage = .review
        } catch {
            // A fila a frente da rede nao e apagada aqui: a poda de antes do plano ja tira, no prazo dela, a transacao que a rede
            // descartou. Apagar tudo numa leitura so (dois nos atrasados logo depois de uma confirmacao) fazia o plano seguinte reusar
            // o nonce de uma transacao viva, como a troca pela rota privada (auditoria 8, 14/11/2026).
            model.error = (error as? LocalizedError)?.errorDescription ?? String(localized: "Não foi possível preparar o envio.")
        }
    }

    /// O valor pelo slider, de 0 ao disponivel. No fim, vira "enviar tudo" (o motor
    /// desconta a taxa). Digitar move o slider junto.
    private func amountSlider(limit: BigUInt, decimals: Int) -> some View {
        let total = Fmt.double(limit, decimals: decimals)
        let typed = model.sendAll ? 1 : (model.amount.map { total > 0 ? min(Fmt.double($0, decimals: decimals) / total, 1) : 0 } ?? 0)
        return VStack(spacing: 2) {
            Slider(value: Binding(get: { typed }, set: { fraction in
                if fraction >= 0.995 {
                    model.sendAll = true
                } else {
                    model.sendAll = false
                    let part = Self.roundDown(limit * BigUInt(UInt64((fraction * 1000).rounded())) / BigUInt(1000))
                    model.amountText = part.isZero ? "" : Fmt.plainDecimal(part, decimals: decimals)
                }
            }), in: 0...1)
            .tint(Palette.accent)
            .disabled(limit.isZero || model.working)
            .accessibilityLabel("Quanto do disponível enviar")
            .accessibilityValue("\(Int((typed * 100).rounded())) por cento")
            HStack {
                ForEach(["0%", "25%", "50%", "75%", String(localized: "Máx")], id: \.self) { label in
                    Text(label).typeStyle(.note).foregroundStyle(Palette.inkMuted)
                    if label != String(localized: "Máx") { Spacer() }
                }
            }
        }
        .padding(.top, Space.md)
        .sensoryFeedback(.selection, trigger: Int((typed * 4).rounded()))
    }

    // MARK: E6 Revisao

    /// O plano confere com o que o dono digitou: mesma carteira, mesma rede, mesmo
    /// destino e mesma tag. A revisao mostra o plano, nunca a intencao, e esta
    /// conferencia e o que garante que os dois sao o mesmo envio.
    private func planMatches(_ plan: SigningPlan) -> Bool {
        guard let chain = model.chain, let destination = model.destination else { return false }
        guard plan.review.kind == .send, plan.chain.id == chain.id, plan.walletID == model.wallet.id else { return false }
        guard Address.sameRecipient(plan.review.recipient, destination.address, chain: chain) else { return false }
        guard PlanIntentCheck.sameTag(plan.review.recipientTag, model.tagText, chain: chain) else { return false }
        // O ativo e o valor que saem, lidos da transacao pelo planejador: o pedido
        // exato, ou no enviar tudo no maximo o saldo que a tela mostrou (a taxa pode
        // ter caido entre a estimativa e o plano) (auditoria 2, M1).
        guard let holding = model.holding, let requested = model.amount else { return false }
        return (try? PlanIntentCheck.send(plan.review, asset: holding.asset, amount: model.sendAll ? nil : requested,
                                          ceiling: holding.amount, chain: chain)) != nil
    }

    private var reviewStage: some View {
        let holding = model.holding!
        // So mostra o "cerca de" (a voz le `firmPrice`), com a hora do preco quando e o ultimo conhecido (pentest de 15/12/2026, D6).
        let displayed = portfolio.displayedQuote(holding.asset)
        let price = displayed?.quote.price
        // O valor em reais sai do plano, o que a transacao move, e nao do campo.
        let amount = model.plan?.review.outgoing?.amount ?? model.amount ?? 0
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let plan = model.plan {
                    Text(plan.review.title).typeStyle(.title).foregroundStyle(Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    if let price {
                        Text("cerca de \(Fmt.fiat(Fmt.double(amount, decimals: holding.asset.decimals) * price, session.currency))")
                            .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, 2)
                        if let since = displayed?.staleSince {
                            Text("Mostrando os preços de \(Fmt.stamp(since)).").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                        }
                    }
                    // So o destino (e a tag ou o memo dele): o contrato do token ficou de fora
                    // (pedido do dono, 14/10/2026). O ativo do plano e conferido em `planMatches`.
                    PlanVerbatimPlate(review: plan.review, onlyDestination: true).padding(.top, Space.lg)
                    PlanDetailLines(review: plan.review, extra: [(String(localized: "De"), model.wallet.name)])
                        .padding(.top, Space.lg)
                    // O destino que e contrato numa rede EVM: a leitura dele, so aqui na revisao (nunca enquanto digita).
                    // O aviso "O destino e um contrato" vira achado dentro do cartao e aparece lendo, no resultado e no
                    // erro; nas outras redes continua faixa. Nao bloqueia nada.
                    if let destination = contractDestination(plan) {
                        DestinationContractReading(chain: destination.chain, address: destination.address).padding(.top, Space.sm)
                    }
                    ForEach(Array(warnings(plan).enumerated()), id: \.offset) { _, warning in
                        Banner(kind: .caution, title: warning).padding(.top, Space.sm)
                    }
                    // A conta com contrato instalado (EIP-7702): tirar o contrato, na rede em que ele foi visto (08/12/2026).
                    if let chain = model.chain, let wallet = session.metadata.wallets.first(where: { $0.id == model.wallet.id }),
                       wallet.foreignControl(on: chain) != nil {
                        RemoveDelegationButton(wallet: wallet, chain: wallet.foreignControlOrigin(on: chain) ?? chain).padding(.top, Space.xs)
                    }
                    if model.wallet.isCold { ColdSignerCard().padding(.top, Space.lg) }
                }
                if model.reviewChanged {
                    Banner(kind: .neutral, title: String(localized: "Os dados da rede foram renovados e o valor ou a taxa mudaram. Confira e confirme de novo."))
                        .padding(.top, Space.md)
                        .accessibilityIdentifier("envio-revisao-renovada")
                }
                if let error = model.error { Banner(kind: .failure, title: error).padding(.top, Space.md) }
            }
            .padding(.bottom, Space.lg)
        }
        // Os dados da rede valem um minuto: perto de vencer, a revisao renova sozinha, aqui
        // mesmo (pedido do dono, 23/10/2026: antes, enviar com o plano vencido voltava a tela
        // do valor).
        .task(id: model.plan?.id) { await keepPlanFresh() }
        .fullScreenCover(item: $coldSign) { sign in ColdSignFlow(model: sign) }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: Space.sm) {
                irreversibleCheck
                if model.wallet.isCold {
                    // A fria: o deslizar e o do aparelho (galeria E, revisao). Aqui o aceite continua, e o botao leva aos toques.
                    PrimaryButton(title: String(localized: "Continuar na Escalibur Cold"),
                                  enabled: model.irreversibleAcknowledged && !model.working && !model.renewing) {
                        Task { await startCold() }
                    }
                    .accessibilityIdentifier("envio-continuar-fria")
                } else {
                    hotSlide
                }
                if model.isFirstSend {
                    Text("Primeiro envio para este endereço? Mandar um valor pequeno antes é a forma mais barata de conferir.")
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted).multilineTextAlignment(.center)
                }
            }
            .padding(.top, Space.sm)
            .background(Palette.void)
        }
    }

    /// Deslizar para enviar, o mesmo dos passos que pedem atencao (pedido do dono, 23/10/2026): um toque sem querer nao
    /// manda dinheiro.
    private var hotSlide: some View {
        SlideToConfirm(title: model.plan?.review.title ?? String(localized: "Enviar"),
                       enabled: model.irreversibleAcknowledged && !model.working && !model.renewing) {
            Task { await send() }
        }
        .id(model.slideAttempt)
        .accessibilityIdentifier("envio-deslizar")
    }

    /// Renova o plano um pouco antes de vencer, enquanto a revisao esta na tela.
    private func keepPlanFresh() async {
        guard let plan = model.plan else { return }
        let wait = SigningPlan.lifetime - Date.now.timeIntervalSince(plan.createdAt) - 5
        if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        guard !Task.isCancelled, model.stage == .review, model.plan?.id == plan.id, !model.working else { return }
        await renewPlan()
    }

    /// Monta o plano de novo com o mesmo pedido, sem sair da revisao. O mesmo conteudo troca
    /// so os dados da rede; outro valor ou outra taxa desmarcam o aceite e avisam. Falhou: o
    /// erro aparece aqui, e nada se assina com o plano velho.
    @discardableResult
    private func renewPlan() async -> SigningPlan? {
        guard let engine, let amount = model.amount, let chain = model.chain, let account = model.account, let old = model.plan else { return nil }
        model.renewing = true
        defer { model.renewing = false }
        await NonceQueue.prune(session, wallet: model.wallet.id, chain: chain, address: account.address)
        guard let request = request(amount: amount, sendAll: model.sendAll) else { return nil }
        do {
            let fresh = try await engine.plan(request)
            guard planMatches(fresh) else {
                model.error = String(localized: "O envio montado não confere com o destino digitado. Nada foi assinado.")
                return nil
            }
            withAnimation(Motion.crossfade) {
                if fresh.review != old.review {
                    model.irreversibleAcknowledged = false
                    model.reviewChanged = true
                }
                model.plan = fresh
                model.error = nil
            }
            return fresh
        } catch {
            // A fila a frente da rede nao e apagada aqui: a poda de antes do plano ja tira, no prazo dela, a transacao que a rede
            // descartou. Apagar tudo numa leitura so (dois nos atrasados logo depois de uma confirmacao) fazia o plano seguinte reusar
            // o nonce de uma transacao viva, como a troca pela rota privada (auditoria 8, 14/11/2026).
            model.error = (error as? LocalizedError)?.errorDescription ?? String(localized: "Não foi possível renovar os dados da rede. Tente de novo.")
            return nil
        }
    }

    /// A caixa de "sei que nao se desfaz", no desenho do aceite da carteira nova.
    private var irreversibleCheck: some View {
        let checked = model.irreversibleAcknowledged
        return Button { model.irreversibleAcknowledged.toggle() } label: {
            HStack(alignment: .top, spacing: Space.sm) {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(checked ? Palette.control : Palette.void)
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(checked ? Palette.inkSoft : Palette.edgeStrong, lineWidth: 1.5))
                    .overlay {
                        if checked { Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(Palette.ink) }
                    }
                    .frame(width: 24, height: 24)
                    .padding(.top, 1)
                Text("Sei que este envio não pode ser desfeito. Depois de confirmado na rede, ninguém consegue devolver, nem a Escalibur.")
                    .typeStyle(.note).foregroundStyle(checked ? Palette.ink : Palette.inkSoft)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(checked ? "Marcado" : "Desmarcado")
        .accessibilityAddTraits(checked ? .isSelected : [])
        .accessibilityIdentifier("envio-irreversivel")
        .sensoryFeedback(.selection, trigger: checked)
    }

    /// Destino G da Stellar com um memo que e numero, contra um M conhecido (ou um contato G
    /// com outro memo) da mesma conta: o mesmo par (conta, ID) do B-6, com o ID no memo. O
    /// memo chega depois da tela do destino, entao o aviso fica na revisao.
    private var memoOtherID: AddressPoisoning.SameAccount? {
        guard let chain = model.chain, chain.family == .stellar, let destination = model.destination, !model.isMuxedStellar,
              !model.tagText.isEmpty else { return nil }
        return AddressPoisoning.sameAccountOtherID(destination.address, tag: model.tagText, among: knownAddresses(chain),
                                                   tagged: Self.taggedContacts(chain, session: session), chain: chain)
    }

    /// O destino que e contrato, numa rede EVM: o cartao "Contrato de destino" aparece, com o aviso dentro.
    private func contractDestination(_ plan: SigningPlan) -> (chain: Chain, address: String)? {
        guard plan.review.warnings.contains(.destinationIsContract), let chain = model.chain, chain.family == .evm,
              let address = model.destination?.address else { return nil }
        return (chain, address)
    }

    private func warnings(_ plan: SigningPlan) -> [String] {
        var out: [String] = []
        // Outra chave ou contrato no controle desta conta (auditoria 8, 14/11/2026): o envio segue, porque tirar o saldo
        // dali e o que o dono precisa fazer, mas ele fica sabendo.
        if let chain = model.chain, let mark = session.metadata.wallets.first(where: { $0.id == model.wallet.id })?.foreignControl(on: chain) {
            out.append(mark.message)
        }
        if let lookalike = model.lookalike { out.append(String(localized: "Endereço parecido com \(Fmt.address(lookalike, chain: model.chain)). Confira o endereço inteiro.")) }
        if model.otherID != nil || memoOtherID != nil {
            out.append(String(localized: "Mesma conta de um endereço que você já usou, com outro ID. Confira o ID com quem vai receber."))
        }
        if model.skippedTag {
            switch tagKind {
            case .tag: out.append(String(localized: "Envio sem tag de destino, por sua escolha."))
            case .memo: out.append(String(localized: "Envio sem memo, por sua escolha."))
            case .comment: out.append(String(localized: "Envio sem comentário, por sua escolha."))
            }
        } else if let chain = model.chain, chain.destinationTag != .none, model.tagText.isEmpty, model.isFirstSend, !model.isMuxedStellar {
            // Primeiro envio para este destino, sem tag, numa rede que tem: se for uma
            // exchange que nao liga a flag da rede, o valor se perde la dentro.
            out.append(PlanWarningText.text(.noDestinationTag, tag: tagKind))
        }
        for warning in plan.review.warnings {
            // O aviso de primeiro envio ja aparece embaixo do botao.
            if warning == .firstSendToAddress, model.isFirstSend { continue }
            // Destino que e contrato numa rede EVM: o aviso esta dentro do cartao da leitura do destino.
            if warning == .destinationIsContract, contractDestination(plan) != nil { continue }
            // O aviso de token fora da lista saiu do envio (pedido do dono, 14/10/2026): a
            // moeda e do saldo do dono, e o ativo do plano e conferido em `planMatches`.
            if case .unverifiedToken = warning { continue }
            if Self.duplicatesScreenLookalike(warning, screenLookalike: model.lookalike, chain: model.chain) { continue }
            out.append(PlanWarningText.text(warning, tag: tagKind, chain: model.chain))
        }
        return out
    }

    /// O endereco parecido do motor e o mesmo da tela, ja na lista: o mesmo aviso duas vezes na revisao (revisao de 02/12/2026).
    /// So sai quando os dois sao a mesma conta (`Address.canonicalRecipient` igual, na rede do envio). Parecido de outro
    /// endereco, sem o da tela, sem rede, ou endereco que nao se le nesta rede: o do motor fica (terceira revisao, 02/12/2026).
    static func duplicatesScreenLookalike(_ warning: PlanReview.Warning, screenLookalike: String?, chain: Chain?) -> Bool {
        guard let screenLookalike, let chain, case .lookalikeAddress(let known) = warning,
              let engine = Address.canonicalRecipient(known, chain: chain),
              let screen = Address.canonicalRecipient(screenLookalike, chain: chain)
        else { return false }
        return engine == screen
    }

    private func send() async {
        // O deslizar volta ao comeco se o envio nao sair desta tela.
        defer { if model.stage == .review { model.slideAttempt += 1 } }
        guard let current = model.plan, let engine, let chain = model.chain, let holding = model.holding else { return }
        // A conferencia do destino vale ate a assinatura: se a validacao rodou de novo
        // depois do Continuar (historico lido tarde, rede trocada), o desafio volta para a
        // tela do destino e nada e assinado.
        guard model.historyLoaded, model.lookalikeCleared, model.destinationStepsDone else {
            model.stage = .destination
            return
        }
        guard planMatches(current) else {
            model.error = String(localized: "O envio montado não confere com o destino digitado. Nada foi assinado.")
            return
        }
        // A marca que chegou depois do destino: nada e assinado para a conta que outra chave controla (15/11/2026).
        if let destination = model.destination, let owner = session.markedOwner(of: destination.address, on: chain) {
            model.error = String(localized: "Este endereço é da carteira \(owner.name), e lá a rede mostrou outra chave no controle. O que for enviado para ele, quem controla essa chave leva.")
            return
        }
        // Dado vencido nao se assina: renova aqui mesmo. Igual ao que o dono viu, segue com o
        // plano novo; diferente (valor ou taxa), mostra e pede para confirmar de novo.
        var renewed = current
        if current.isExpired() {
            guard let fresh = await renewPlan(), fresh.review == current.review else { return }
            renewed = fresh
        }
        let plan = renewed
        // O pedido de pagamento que venceu entre a leitura e a assinatura: o comerciante pode nao creditar (rodada 3).
        if let expiry = model.linkExpiry, expiry.address == model.destinationText, PaymentLink.expired(expiry.expiresAt) {
            model.error = String(localized: "Este pedido de pagamento venceu. Peça um novo a quem cobrou.")
            return
        }
        // Ate a assinatura: uma troca ou outro envio deste ativo pode ter saido depois da revisao.
        if let address = model.account?.address, sellsInFlight(chain: chain, address: address) { return }
        // Sem cotacao, o valor em reais e desconhecido e a voz e pedida (falha fechada). So a cotacao da fonte: a convertida na
        // troca de moeda e uma estimativa e nao decide (`firmPrice`).
        let price = portfolio.firmPrice(of: holding.asset)
        let moved = plan.review.outgoing?.amount ?? model.amount ?? 0
        let fiat = price.map { Fmt.double(moved, decimals: holding.asset.decimals) * $0 }
        guard await VoiceGate.shared.confirm(.send(fiat: fiat), session: session) else { return }
        // O autoteste da assinatura antes da passphrase e do PIN, fora da thread principal: com um defeito do aparelho,
        // nada e pedido a toa (o Signer confere de novo antes de abrir o cofre; revisao da decima terceira passada).
        guard (try? await Offload.run({ SigningSelfTest.passed(for: plan) })) == true else {
            model.error = SigningSelfTest.Failure().errorDescription
            return
        }
        // Carteira com passphrase: a passphrase antes do Face ID ou do PIN, conferida dentro do assinador. Ela nunca fica
        // salva e sai zerada logo depois de assinar (pedido do dono, 05/11/2026; ver `PassphraseGate.sign`).
        model.working = true
        defer { model.working = false }
        let signed: [SignedTransaction]
        switch await PassphraseGate.shared.sign(plan, session: session, auth: auth, reason: plan.review.title) {
        case .signed(let result):
            // De novo depois da voz, da passphrase e do Face ID: uma leitura do historico chegada nesse meio tempo pode ter
            // achado um parecido. Os bytes assinados ficam aqui, sem sair (revisao de seguranca de 06/11/2026).
            guard model.historyLoaded, model.lookalikeCleared, model.destinationStepsDone, planMatches(plan) else {
                model.stage = .destination
                return
            }
            // O prazo do pedido de novo depois da voz e do PIN, que podem demorar: vencido no meio, nada sai (rodada 4).
            if let expiry = model.linkExpiry, expiry.address == model.destinationText, PaymentLink.expired(expiry.expiresAt) {
                model.error = String(localized: "Este pedido de pagamento venceu. Peça um novo a quem cobrou.")
                return
            }
            signed = result
        case .cancelled:
            return
        case .waiting(let wait):
            model.error = wait
            return
        case .failed(let error):
            model.error = (error as? Signer.Failure) == .passphraseMismatch ? PassphraseGate.mismatchMessage
                : AuthCoordinator.refusalMessage(error) ?? (error as? LocalizedError)?.errorDescription ?? String(localized: "O envio não saiu. Nada foi debitado.")
            model.stage = .review
            return
        }
        model.stage = .sending
        await transmit(signed, plan: plan, engine: engine, chain: chain)
    }

    /// "Continuar na Escalibur Cold": as mesmas conferencias de antes de assinar do envio quente (destino, plano, marca, prazo do
    /// plano e do pedido de pagamento, troca em andamento), e o pedido de cada transacao do plano montado aqui, antes do
    /// primeiro toque. Sem voz, passphrase nem Face ID: quem confirma e o dono, no aparelho, com o PIN dele e o deslizar (e,
    /// na carteira com passphrase, a passphrase digitada so no aparelho).
    private func startCold() async {
        guard let current = model.plan, let engine, let chain = model.chain, let holding = model.holding else { return }
        guard model.historyLoaded, model.lookalikeCleared, model.destinationStepsDone else {
            model.stage = .destination
            return
        }
        guard planMatches(current) else {
            model.error = String(localized: "O envio montado não confere com o destino digitado. Nada foi assinado.")
            return
        }
        if let destination = model.destination, let owner = session.markedOwner(of: destination.address, on: chain) {
            model.error = String(localized: "Este endereço é da carteira \(owner.name), e lá a rede mostrou outra chave no controle. O que for enviado para ele, quem controla essa chave leva.")
            return
        }
        var plan = current
        if current.isExpired() {
            guard let fresh = await renewPlan(), fresh.review == current.review else { return }
            plan = fresh
        }
        if let expiry = model.linkExpiry, expiry.address == model.destinationText, PaymentLink.expired(expiry.expiresAt) {
            model.error = String(localized: "Este pedido de pagamento venceu. Peça um novo a quem cobrou.")
            return
        }
        if let address = model.account?.address, sellsInFlight(chain: chain, address: address) { return }
        let orders: [ColdOrder]
        do {
            // A carteira do aparelho de que as contas foram lidas: com a passphrase, o aparelho a pede na tela dele.
            orders = try ColdOrderBuilder.build(plan, wallet: model.wallet.coldOrderWallet)
        } catch ColdOrderError.tooLarge {
            model.error = String(localized: "Este envio junta partes demais para a Escalibur Cold guardar. Envie um valor menor, ou divida em dois envios.")
            return
        } catch {
            model.error = String(localized: "A Escalibur Cold ainda não assina este envio. Nada foi assinado.")
            return
        }
        let display = orders[orders.count - 1].display
        let amount = Fmt.crypto(display.amount, decimals: holding.asset.decimals, symbol: holding.asset.symbol, style: .full)
        // A Solana nao leva a taxa na transacao: vem da linha da revisao que o planejador escreveu.
        let feeLine = plan.review.lines.first { $0.label == String(localized: "Taxa da rede") }?.value
        let fee: String
        if chain.family == .solana {
            fee = feeLine ?? ""
        } else if let value = display.fee {
            fee = Fmt.crypto(value, decimals: chain.nativeDecimals, symbol: chain.nativeSymbol, style: .full)
        } else {
            // TRX: a rede queima banda e o pedido nao leva taxa; o aparelho nao mostra. A estimativa esta na revisao do app.
            fee = String(localized: "Não aparece no aparelho")
        }
        let summary = ColdSignModel.Summary(
            title: plan.review.title, amount: amount, destination: display.destination, fee: fee, network: chain.name,
            parts: (plan.transactions.first as? UTXOSignableTransaction)?.unsigned.inputs.count ?? 1,
            hasPassphrase: model.wallet.coldOrderWallet == .passphrase, riskMarked: false, context: String(localized: "Envio de \(amount)")
        )
        // Enquanto os toques correm, a revisao nao renova o plano por baixo: o pedido entregue e o deste plano.
        model.working = true
        // Depois da busca, antes de anotar o envio sem resposta: o prazo pela hora da rede (a revisao no aparelho nao tem
        // prazo). Vencida, nada e anotado nem transmitido; sem leitura, segue como sempre (revisao da passphrase, B-B1).
        let expired: @MainActor ([SignedTransaction]) async -> Bool = { signed in await engine.expiry(of: signed, plan: plan, chain: chain) == .expired }
        coldSign = ColdSignModel(plan: plan, orders: orders, summary: summary, wallet: model.wallet, expired: expired) { signed in
            coldSign = nil
            model.working = false
            // As conferencias de depois de assinar, como na quente: os toques e a camera podem levar minutos, e uma leitura do
            // historico, um destino mexido, a marca de outra chave ou o prazo do pedido de pagamento podem ter chegado nesse
            // meio tempo. Os bytes assinados ficam aqui, sem sair.
            guard model.historyLoaded, model.lookalikeCleared, model.destinationStepsDone, planMatches(plan) else {
                model.stage = .destination
                return
            }
            if let destination = model.destination, let owner = session.markedOwner(of: destination.address, on: chain) {
                model.error = String(localized: "Este endereço é da carteira \(owner.name), e lá a rede mostrou outra chave no controle. O que for enviado para ele, quem controla essa chave leva.")
                return
            }
            if let expiry = model.linkExpiry, expiry.address == model.destinationText, PaymentLink.expired(expiry.expiresAt) {
                model.error = String(localized: "Este pedido de pagamento venceu. Peça um novo a quem cobrou.")
                return
            }
            model.stage = .sending
            Task { await transmit(signed, plan: plan, engine: engine, chain: chain) }
        } onClose: {
            coldSign = nil
            model.working = false
        }
    }

    /// Transmite os bytes assinados. Erro aqui nao quer dizer que nada saiu: a rede pode
    /// ter recebido e a resposta se perdido. A tela diz isso, acompanha o id que ja se
    /// conhece e so oferece transmitir de novo os mesmos bytes, nunca montar outro envio.
    private func transmit(_ signed: [SignedTransaction], plan: SigningPlan, engine: any SendEngine, chain: Chain) async {
        // Item 4 (auditoria de 17/12/2026): o envio em curso conta como trafego da carteira dele no intervalo da troca.
        let gapPass = WalletSwitchGap.shared.sending(session.metadata.wallets.first { $0.id == plan.walletID })
        defer { WalletSwitchGap.shared.ended(gapPass) }
        // Travou entre assinar e transmitir: nada sai. Travado, o que o envio anota abaixo (nonce,
        // troco, a conta de envios sem a frase de voz) nao gravaria, e o proximo envio repetiria o
        // nonce ou escaparia da conta da voz (caca de bugs de 25/10/2026). Destravado, o dono envia
        // de novo.
        guard session.phase == .unlocked else {
            model.error = WalletError.locked.errorDescription
            model.stage = model.unsureSigned == nil ? .review : .unsure
            return
        }
        // Fora da EVM, o envio fica anotado antes de os bytes sairem (`UnsureSend`): se a resposta nao vier, ou o sistema matar
        // o app no meio, a Atividade segue mostrando a linha e a conta nao monta outro envio por cima dele. Antes, travar ou
        // fechar a tela do envio sem resposta apagava o unico rastro, e o dono podia pagar duas vezes (pentest de 17/11/2026).
        // Antes de qualquer outra anotacao, e sem o registro gravado nada sai: os bytes assinados ficam aqui.
        var unsure: UnsureSend?
        if UnsureSends.applies(to: chain), let address = model.account?.address, let hash = signed.last?.id, let asset = model.holding?.asset {
            // c-214: o prazo dos bytes vai junto (Solana, XRP Ledger, Stellar): a conta solta com a prova da rede, e nao em 30 minutos.
            let window = sendSigningWindow(model.wallet)
            let bound = await engine.unsureBound(for: plan, signed: signed, window: window)
            unsure = UnsureSend(wallet: model.wallet.id, chainID: chain.id, address: address, hash: hash, sentAt: .now, asset: asset,
                                amount: plan.review.outgoing?.amount ?? model.amount ?? 0, recipient: model.destination?.address,
                                context: engine.unsureContext(for: plan, window: window), bound: bound)
        }
        if let unsure, !UnsureSendLedger.record(session, unsure) {
            model.error = String(localized: "Não foi possível preparar o envio.")
            model.stage = model.unsureSigned == nil ? .review : .unsure
            return
        }
        // O que o plano consome (nonce EVM, indice de troco UTXO) fica anotado antes da
        // transmissao: se ela sair sem resposta, o proximo envio nao repete nenhum dos
        // dois. Anotar de novo numa retransmissao nao muda nada.
        // A gravacao da fila recusada: nada sai (B3, revisao final de 08/12/2026). Os bytes assinados ficam aqui.
        if let address = model.account?.address,
           !NonceQueue.record(session, wallet: model.wallet.id, chain: chain, address: address, plan: plan, signed: signed,
                              sells: model.holding?.asset.id) {
            model.error = String(localized: "Não foi possível preparar o envio.")
            model.stage = model.unsureSigned == nil ? .review : .unsure
            return
        }
        // Sobre o uso gravado, e nao o da foto da tela, como o Android (rodada 8 da auditoria 8).
        session.update(model.wallet.id) { stored in
            if let usage = engine.usage(after: plan, current: stored.utxoUsage[chain.id]) { stored.utxoUsage[chain.id] = usage }
        }
        // Conta na sequencia de envios sem a frase ja na transmissao: mesmo sem resposta,
        // o envio pode ter saido (falha para o lado de pedir a frase antes).
        VoiceGate.shared.noteSendTransmitted(session: session)
        do {
            let id = try await engine.broadcast(signed, chain: chain)
            model.unsureSigned = nil
            model.unsureDetail = nil
            if let unsure { UnsureSendLedger.remove(session, hash: unsure.hash, wallet: unsure.wallet, chainID: unsure.chainID) }
            await finish(id: id, plan: plan, engine: engine, chain: chain)
        } catch {
            model.resultID = signed.last?.id
            model.unsureSigned = signed
            model.unsureDetail = (error as? LocalizedError)?.errorDescription
            model.stage = .unsure
            // A linha ja aparece em "Pendentes": a tela do envio sem resposta oferece fechar e acompanhar na Atividade.
            if let unsure, session.phase == .unlocked { ActivityFeed.shared.noteSent(unsure.entry(unanswered: UnsureSendLedger.note), wallet: unsure.wallet) }
        }
    }

    private func finish(id: String, plan: SigningPlan, engine: any SendEngine, chain: Chain) async {
        model.resultID = id
        // Saiu: o registro de envio sem resposta, se havia (o que confirmou depois, com a tela aberta), sai.
        UnsureSendLedger.remove(session, hash: id, wallet: model.wallet.id, chainID: chain.id)
        let address = model.destination?.address
        let walletID = model.wallet.id
        // Saiu: o registro vale mesmo que o app tenha travado durante a transmissao.
        session.whenUnlocked { session in
            // O destino de um envio da fria fica so na memoria da sessao (`AppSession.noteSent`).
            if let address { session.noteSent(address, chainID: chain.id, wallet: walletID) }
            session.metadata.settings.completedSends = (session.metadata.settings.completedSends ?? 0) + 1
            try? session.persist()
        }
        model.stage = .done
        // O envio aparece ja em "Pendentes" na Atividade: a leitura da rede pode levar minutos (pedido do dono, 08/11/2026). O
        // valor e o do plano (em "enviar tudo", sem a taxa); travado no meio, ou com a carteira apagada, nada fica na memoria.
        if session.phase == .unlocked, session.metadata.wallets.contains(where: { $0.id == model.wallet.id }) {
            ActivityFeed.shared.noteSent(ActivityEntry(id: "enviado-\(chain.id)-\(id)", chainID: chain.id, direction: .sent, asset: model.holding?.asset,
                                                       amount: plan.review.outgoing?.amount ?? model.amount ?? 0, counterparty: address, date: .now,
                                                       status: .pending(nil), fee: nil, hash: id, suspicious: false), wallet: model.wallet.id)
        }
        await track(engine: engine, id: id, chain: chain)
    }

    /// Enquanto a resposta e incerta, pergunta a rede pelo id ja conhecido: se ela
    /// conhece a transacao, o envio saiu.
    private func watchUnsure() async {
        guard let engine, let chain = model.chain, let plan = model.plan, let id = model.resultID else { return }
        let walletID = model.wallet.id
        for _ in 0..<40 where model.stage == .unsure {
            try? await Task.sleep(for: .seconds(chain.typicalConfirmationSeconds > 60 ? 15 : 4))
            guard model.stage == .unsure else { return }
            // Auditoria de 17/12/2026, M3: so com a carteira do envio aberta e o app destravado, contada no intervalo da troca de
            // carteira. Com outra aberta, esta volta nao pergunta (o envio incerto fica no registro, `UnsureSendLedger`).
            if case .confirmed? = await WalletSwitchGap.shared.polling(walletID, session: session, { await engine.status(id, chain: chain) }) {
                model.unsureSigned = nil
                await finish(id: id, plan: plan, engine: engine, chain: chain)
                return
            }
        }
    }

    private func retransmit() async {
        guard let signed = model.unsureSigned, let engine, let chain = model.chain, let plan = model.plan else { return }
        model.working = true
        defer { model.working = false }
        model.stage = .sending
        await transmit(signed, plan: plan, engine: engine, chain: chain)
    }

    private var unsureStage: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()
            Image(systemName: "questionmark.circle").font(.system(size: 44)).foregroundStyle(Palette.caution)
            Text("Não deu para confirmar o envio").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.md)
            Text("A rede não respondeu com certeza, e a transação assinada pode já estar a caminho. Não monte outro envio: transmitir de novo usa os mesmos dados e não paga duas vezes. O app continua perguntando à rede por esta transação.")
                .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xs)
                .fixedSize(horizontal: false, vertical: true)
            if let detail = model.unsureDetail {
                Text(detail).typeStyle(.note).foregroundStyle(Palette.inkMuted).padding(.top, Space.sm)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if let id = model.resultID, let url = model.chain?.explorerURL(tx: id) {
                Link(destination: url) {
                    Text("Procurar no \(model.chain?.explorerName ?? "explorador")").typeStyle(.action)
                        .frame(maxWidth: .infinity).frame(height: Height.secondary)
                }
                .buttonStyle(SecondaryStyle())
            }
            PrimaryButton(title: String(localized: "Transmitir de novo"), loading: model.working) { Task { await retransmit() } }.padding(.top, Space.sm)
            TertiaryButton(title: String(localized: "Fechar e acompanhar na Atividade"), action: close).frame(maxWidth: .infinity)
        }
        .task(id: model.resultID) { await watchUnsure() }
    }

    /// Pergunta a rede ate o resultado. Rede lenta: a cada 15 s, por 10 minutos. Rede rapida: a cada 3 s nos 2 primeiros
    /// minutos e a cada 6 s ate os 6 minutos. Antes parava em 2 minutos, e o "venceu" da Solana (o prazo do blockhash mais a
    /// folga, uns 2 minutos e meio com tudo respondendo) chegava depois: a tela ficava em "pendente" para sempre (08/12/2026).
    private func track(engine: any SendEngine, id: String, chain: Chain) async {
        let slow = chain.typicalConfirmationSeconds > 60
        var elapsed = 0
        let walletID = model.wallet.id
        while elapsed < (slow ? 600 : 360), !Task.isCancelled {
            // M3: a mesma regra (a carteira do envio aberta, contada no intervalo); com outra aberta, esta volta nao pergunta.
            if let status = await WalletSwitchGap.shared.polling(walletID, session: session, { await engine.status(id, chain: chain) }) {
                model.status = status
                if status != .pending {
                    settled(status, id: id, chain: chain)
                    return
                }
            }
            let pause = slow ? 15 : (elapsed < 120 ? 3 : 6)
            try? await Task.sleep(for: .seconds(pause))
            elapsed += pause
        }
    }

    /// A rede respondeu sobre o envio: a linha da Atividade muda de situacao, e o saldo e o historico desta rede leem de novo,
    /// sem esperar o prazo de cada um (pedido do dono, 08/11/2026: o saldo so mudava depois de minutos).
    private func settled(_ status: TransferStatus, id: String, chain: Chain) {
        let walletID = model.wallet.id
        if case .failed(let reason) = status {
            ActivityFeed.shared.settleSent(hash: id, wallet: walletID, status: .failed(reason))
        } else {
            ActivityFeed.shared.settleSent(hash: id, wallet: walletID, status: .confirmed)
        }
        session.metadata.activityFetched?[walletID]?[chain.id] = nil
        // A fila de nonces solta a conta na hora em que a tela ve a confirmacao, sem esperar o proximo envio (08/12/2026).
        if chain.family == .evm, let address = model.account?.address {
            Task { await NonceQueue.prune(session, wallet: walletID, chain: chain, address: address) }
        }
        // So a carteira que esta na tela, e so esta rede: com outra escolhida, ler a que enviou punha o historico dela na
        // Atividade da outra, e ligava as duas para quem ve a rede (revisao de seguranca, 08/11/2026).
        Task {
            guard session.phase == .unlocked, let wallet = session.selectedWallet, wallet.id == walletID else { return }
            await portfolio.refreshChain(chain, wallet: wallet, session: session)
            guard session.phase == .unlocked, session.selectedWallet?.id == walletID else { return }
            await ActivityFeed.shared.load(wallet, disabled: session.metadata.settings.disabledChainIDs, session: session,
                                           balances: portfolio.balances)
        }
    }

    // MARK: E8 Status

    /// Enviando: a moeda indo para o destino, como na troca. Enviado: a moeda girando com
    /// o selo, e a confirmacao da rede embaixo (pedido do dono, 14/10/2026).
    private var statusStage: some View {
        VStack(spacing: 0) {
            Spacer()
            if model.stage == .sending {
                SwapProcessingIndicator(sell: model.holding?.asset, buy: nil, destinationSymbol: MainTabs.walletSymbol)
                    .frame(maxWidth: .infinity)
                Text("Enviando").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.lg)
                Text(sendingLine).typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xs)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                if model.wallet.isCold {
                    Text("Assinado pela Escalibur Cold. O app transmite para a rede.").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                        .multilineTextAlignment(.center).padding(.top, Space.md)
                }
            } else {
                switch model.status {
                case .pending, .confirmed:
                    CoinFlipBadge(asset: model.holding?.asset, showsNetwork: false)
                    Text("Enviado").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.lg)
                    Text(sendingLine).typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xs)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    confirmationLine.padding(.top, Space.md)
                case .failed(let reason):
                    Image(systemName: "xmark.octagon.fill").font(.system(size: 44)).foregroundStyle(Palette.down)
                    Text("A rede recusou o envio").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.md)
                    Text(reason).typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.xs)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if let id = model.resultID, let url = model.chain?.explorerURL(tx: id) {
                Link(destination: url) {
                    Text("Ver no \(model.chain?.explorerName ?? "explorador")").typeStyle(.action)
                        .frame(maxWidth: .infinity).frame(height: Height.secondary)
                }
                .buttonStyle(SecondaryStyle())
            }
            if model.stage != .sending {
                PrimaryButton(title: String(localized: "Concluir"), action: close).padding(.top, Space.sm)
            }
        }
        .sensoryFeedback(.success, trigger: model.stage == .done)
    }

    /// "0,5 ETH para 0x12ab…34cd": o valor que a transacao move, do plano.
    private var sendingLine: String {
        guard let holding = model.holding else { return "" }
        let amount = model.plan?.review.outgoing?.amount ?? model.amount ?? 0
        let value = Fmt.crypto(amount, decimals: holding.asset.decimals, symbol: holding.asset.symbol, style: .full)
        guard let address = model.destination?.address else { return value }
        return String(localized: "\(value) para \(KnownExchanges.name(for: address) ?? Fmt.address(address, chain: model.chain))")
    }

    /// Enquanto a rede nao confirma, quanto costuma levar. Confirmado, nada: o "Enviado" e a
    /// moeda girando ja dizem, e a linha "confirmado na rede, com X confirmacoes" saiu (pedido
    /// do dono, 23/10/2026).
    @ViewBuilder
    private var confirmationLine: some View {
        if case .confirmed = model.status {
            EmptyView()
        } else if let chain = model.chain {
            HStack(spacing: Space.xs) {
                ProgressView().controlSize(.small).tint(Palette.inkSoft)
                Text(chain.family == .utxo
                     ? "A primeira confirmação leva cerca de \(chain.typicalConfirmationSeconds / 60) minutos. Pode fechar o app."
                     : chain.id == "xrpl" ? "Confirmando no \(chain.name), cerca de \(chain.typicalConfirmationSeconds) segundos."
                     : "Confirmando na \(chain.name), cerca de \(chain.typicalConfirmationSeconds) segundos.")
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Exchanges conhecidas por endereco de deposito, para lembrar a tag ou o memo
/// mesmo quando a conta nao liga a flag da rede. Lista compilada, preenchida so com
/// enderecos conferidos na pagina de deposito publicada pela propria exchange;
/// vazia ate essa conferencia. A flag da propria rede (RequireDest, SEP-29) cobre a
/// maioria das exchanges e ja e lida em todo envio.
enum KnownExchanges {
    static let byAddress: [String: String] = [:]

    static func name(for address: String) -> String? { byAddress[address] }
}

/// O endereco de um QR ou de um link colado; a leitura e o `PaymentLink` do Kit.
enum PaymentURI {
    struct Reading: Equatable {
        let address: String
        let chainID: String?
        /// A familia que o esquema do link indica ("ethereum:" e EVM mesmo sem rede).
        var family: ChainFamily? = nil
        var tag: String? = nil
        /// Por que o link foi recusado; nil quando foi lido.
        let problem: String?
        /// A moeda que o link pede, quando pede uma (rodada 1 da auditoria 8).
        var asset: PaymentLink.RequestedAsset? = nil
        /// O prazo do pedido, conferido de novo na assinatura (rodada 3 da auditoria 8).
        var expiresAt: UInt64? = nil
    }

    /// O link de outra rede que a da tela: "litecoin:" na tela de Bitcoin, ou "ethereum:"
    /// sem rede na tela da Aptos (os dois aceitam endereco com a mesma forma), e recusado
    /// (auditoria 4, B-4).
    static func networkProblem(_ reading: Reading, chain: Chain) -> String? {
        if let asked = reading.chainID, asked != chain.id {
            let name = Chain.find(asked)?.name ?? String(localized: "outra rede")
            return String(localized: "Este pedido é da rede \(name), e o envio é pela \(chain.name). Confira com quem pediu antes de enviar.")
        }
        if let family = reading.family, family != chain.family {
            return String(localized: "Este pedido é de outra rede, e o envio é pela \(chain.name). Confira com quem pediu antes de enviar.")
        }
        return nil
    }

    static func read(_ text: String) -> Reading {
        do {
            let reading = try PaymentLink.read(text)
            return Reading(address: reading.address, chainID: reading.chainID, family: reading.family, tag: reading.tag, problem: nil,
                           asset: reading.asset, expiresAt: reading.expiresAt)
        } catch PaymentLink.Problem.tooLong {
            return Reading(address: "", chainID: nil, problem: String(localized: "Este código é longo demais para ser um endereço."))
        } catch PaymentLink.Problem.containsPhrase {
            // Nada do codigo vai para o campo (auditoria 4, C7-13).
            return Reading(address: "", chainID: nil, problem: PhraseGuard.wordsMessage)
        } catch PaymentLink.Problem.containsPrivateKey {
            return Reading(address: "", chainID: nil, problem: PhraseGuard.keyMessage)
        } catch PaymentLink.Problem.unknownScheme {
            return Reading(address: "", chainID: nil, problem: String(localized: "O app não reconhece este tipo de link. Cole só o endereço."))
        } catch PaymentLink.Problem.unsupportedNetwork {
            return Reading(address: "", chainID: nil, problem: String(localized: "Este pedido de pagamento é de uma rede que a Escalibur não envia. Confira com quem pediu."))
        } catch PaymentLink.Problem.unsupportedMemo {
            return Reading(address: "", chainID: nil, problem: String(localized: "Este pedido traz um memo que o app não envia como está. Cole só o endereço e digite o memo, conferindo com quem pediu."))
        } catch PaymentLink.Problem.expiredRequest {
            return Reading(address: "", chainID: nil, problem: String(localized: "Este pedido de pagamento venceu. Peça um novo a quem cobrou."))
        } catch {
            return Reading(address: "", chainID: nil, problem: String(localized: "Este pedido de pagamento não pôde ser lido com segurança. Peça só o endereço."))
        }
    }
}

/// Parte do valor esta numa ordem de venda aberta: para enviar, cancela a ordem antes, ou
/// envia so o que esta livre (pedido do dono, 14/10/2026). O cancelamento passa pela
/// mesma revisao, PIN e assinatura de Ordens abertas, e o valor so fica livre quando a
/// rede confirma (ate la a ordem ainda pode executar).
struct LockedOrdersSheet: View {
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    @Environment(\.dismiss) private var dismiss
    @Bindable var model: SendModel
    /// O disponivel do envio, antes de descontar as ordens.
    let limit: BigUInt
    let reload: () async -> Void
    @State private var cancelling: TradeReviewFlow.Item?

    private var asset: Asset? { model.holding?.asset }
    private var free: BigUInt { limit.subtractingReportingUnderflow(model.locked) ?? BigUInt() }
    private var released: Bool { model.amount.map { $0 <= free } ?? false }

    private func amount(_ value: BigUInt) -> String {
        guard let asset else { return "" }
        return Fmt.crypto(value, decimals: asset.decimals, symbol: asset.symbol)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: String(localized: "Moeda em ordem de venda")) { dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: Space.md) {
                    Text(summary).typeStyle(.body).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                    // As ordens como em Ordens abertas, linha por linha (pedido do dono, 17/10/2026).
                    VStack(spacing: 0) {
                        ForEach(model.sellingOrders) { order in row(order) }
                    }
                    if released {
                        Banner(kind: .neutral, title: String(localized: "Liberado. O valor que você digitou já pode ser enviado."))
                    }
                }
                .padding(.horizontal, Space.gutter)
                .padding(.top, Space.md)
                .padding(.bottom, Space.lg)
            }
            VStack(spacing: Space.sm) {
                if released {
                    PrimaryButton(title: String(localized: "Continuar o envio")) { dismiss() }
                } else if !free.isZero {
                    SecondaryButton(title: String(localized: "Enviar só o livre, \(amount(free))")) {
                        model.sendAll = false
                        model.amountText = Fmt.plainDecimal(free, decimals: asset?.decimals ?? 0)
                        dismiss()
                    }
                }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.bottom, Space.xs)
        }
        .presentationDetents([.large])
        // O fundo escuro da tela, nao o da folha (pedido do dono, 17/10/2026).
        .presentationBackground(Palette.void)
        .presentationCornerRadius(Radius.sheet)
        // Rele a cada 6 s: a ordem cancelada sai da lista quando a rede confirma.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: OpenOrdersSection.pollInterval)
                guard !Task.isCancelled else { return }
                await reload()
            }
        }
        .fullScreenCover(item: $cancelling) { item in
            TradeReviewFlow(item: item) { completed in
                if completed, case .cancel(let order, _) = item.kind {
                    OpenOrdersBook.shared.markCancelling(order.id)
                }
                cancelling = nil
                if completed { Task { await reload() } }
            }
        }
    }

    private var summary: String {
        let wanted = model.amount.map(amount) ?? ""
        return String(localized: "Do disponível de \(amount(limit)), \(amount(min(model.locked, limit))) estão reservados em ordens de venda abertas. ")
            + String(localized: "Para enviar \(wanted), cancele a ordem antes. O que ela não vendeu volta a ficar livre na carteira assim que a rede confirmar.")
    }

    /// A linha de Ordens abertas: a moeda com a rede, o que vende, o minimo, o preco e o
    /// prazo contando, e o cancelar na ponta.
    private func row(_ order: OpenOrder) -> some View {
        let sell = TradedAssets.resolve(order.sellAssetID, listed: order.sell, chain: order.chain, session: session, portfolio: portfolio)
        let buy = TradedAssets.resolve(order.buyAssetID, listed: order.buy, chain: order.chain, session: session, portfolio: portfolio)
        let sent = OpenOrdersBook.shared.isCancelling(order.id)
        let unverified = sell?.origin != nil
        return HStack(spacing: Space.sm) {
            CoinLogo(coingeckoID: sell?.coingeckoID, symbol: sell?.symbol ?? "?", size: 36, network: order.chain,
                     unverified: unverified, logoAsset: unverified ? sell : nil)
            VStack(alignment: .leading, spacing: 2) {
                Text("Vende \(OpenOrdersSection.amount(order.totalSell ?? order.remainingSell, sell)) na \(order.chain.name)").typeStyle(.row).foregroundStyle(Palette.ink)
                if let received = order.receivedBuy, !received.isZero {
                    Text("Recebido \(OpenOrdersSection.amount(received, buy)), falta vender \(OpenOrdersSection.amount(order.remainingSell, sell))")
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("por no mínimo \(OpenOrdersSection.amount(order.minimumBuy, buy))").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                }
                if let price = OpenOrdersSection.limitPrice(order, sell: sell, buy: buy) {
                    Text(price).typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1).minimumScaleFactor(0.8)
                }
                if sent {
                    Text("Cancelamento enviado. Esperando a rede confirmar.")
                        .typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                } else {
                    OrderExpiryText(date: order.expiresAt).typeStyle(.note).foregroundStyle(Palette.inkMuted)
                }
            }
            Spacer(minLength: Space.sm)
            if sent {
                ProgressView().tint(Palette.inkSoft)
            } else if let via = OpenOrdersSection.safest(order.cancellations),
                      session.selectedWallet.map({ !$0.isWatchOnly || $0.trades(on: order.chain) }) == true {
                Button { cancelling = TradeReviewFlow.Item(kind: .cancel(order, via), chain: order.chain, fiat: nil) } label: {
                    Text("Cancelar").typeStyle(.label).foregroundStyle(Palette.down)
                        .padding(.horizontal, Space.sm).frame(height: 34)
                        .background(Capsule(style: .continuous).fill(Palette.rail))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("envio-cancelar-ordem")
            }
        }
        .frame(minHeight: Height.row)
        .padding(.vertical, Space.xxs)
    }
}

/// Um endereco com o trecho que o dono le e digita destacado.
struct MarkedAddress: View {
    let label: String
    let address: String
    let segment: AddressPoisoning.Segment?
    /// Esconde o trecho: o dono le na fonte, e nao copia da propria tela o que um programa
    /// no computador pode ter trocado (revisao da auditoria 4, M-1).
    var masked = false

    var body: some View {
        var shown = address
        var marked = segment
        if masked, let segment, segment.start + segment.length <= address.count {
            let start = address.index(address.startIndex, offsetBy: segment.start)
            let end = address.index(start, offsetBy: segment.length)
            // O nome inteiro escondido vai em 8 pontos fixos: um por letra diria o tamanho do colado (revisao de seguranca, 08/11/2026).
            let dots = AddressPoisoning.coversAll(segment, of: address) ? 8 : segment.length
            shown.replaceSubrange(start..<end, with: String(repeating: "•", count: dots))
            marked = AddressPoisoning.Segment(start: segment.start, length: dots)
        }
        var text = AttributedString(shown)
        if let segment = marked,
           let lower = text.characters.index(text.startIndex, offsetBy: segment.start, limitedBy: text.endIndex),
           let upper = text.characters.index(lower, offsetBy: segment.length, limitedBy: text.endIndex) {
            text[lower..<upper].foregroundColor = Palette.caution
            text[lower..<upper].underlineStyle = .single
        }
        return VStack(alignment: .leading, spacing: 2) {
            Text(label).typeStyle(.note).foregroundStyle(Palette.inkMuted)
            Text(text).font(TypeStyle.mono.font).foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.disabled)
        }
    }
}

/// Os caracteres da conferencia do endereco, um por caixa (pedido do dono, 27/10/2026): da para ver
/// quantos faltam e qual vem agora, marcado na cor de acao. O campo de verdade fica por cima, sem
/// cor, e recebe o teclado; espaco nao entra, e o que passa do tamanho do trecho fica de fora.
/// O nome inteiro de uma conta NEAR (`limit`) nao cabe em caixas: um campo so, que aceita mais que o trecho,
/// para o nome verdadeiro mais comprido nao parar no tamanho do colado.
struct CharacterBoxes: View {
    @Binding var text: String
    var count = 6
    /// O nome inteiro: campo unico ate este tamanho.
    var limit: Int?
    let identifier: String
    @State private var focused = false

    var body: some View {
        let typed = Array(text)
        Group {
            if let limit {
                // Sem contagem: "x de N" diria o tamanho do colado, e cortar o nome verdadeiro ate caber passaria com o comeco.
                ChallengeTextField(text: $text, isFocused: $focused, limit: limit, identifier: identifier)
                    .padding(.horizontal, Space.sm).frame(height: 56)
                    .background(RoundedRectangle(cornerRadius: Radius.track, style: .continuous).fill(Palette.control))
                    .overlay(RoundedRectangle(cornerRadius: Radius.track, style: .continuous)
                        .stroke(focused ? Palette.accent : Palette.edgeStrong, lineWidth: 1.5))
                    .contentShape(Rectangle())
                    .onTapGesture { focused = true }
            } else {
                ZStack {
                    HStack(spacing: Space.xs) {
                        ForEach(0..<count, id: \.self) { index in
                            let current = focused && index == min(typed.count, count - 1)
                            Text(index < typed.count ? String(typed[index]) : "")
                                .font(.system(size: 22, weight: .semibold, design: .monospaced)).foregroundStyle(Palette.ink)
                                .frame(width: 46, height: 56)
                                // Cada caixa com fundo e contorno a vista: no escuro sobre escuro elas sumiam (pedido do dono, 08/11/2026).
                                .background(RoundedRectangle(cornerRadius: Radius.track, style: .continuous).fill(Palette.control))
                                .overlay(RoundedRectangle(cornerRadius: Radius.track, style: .continuous)
                                    .stroke(current ? Palette.accent : Palette.edgeStrong, lineWidth: 1.5))
                        }
                    }
                    ChallengeTextField(text: $text, isFocused: $focused, limit: count, identifier: identifier, masked: true)
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { focused = true }
            }
        }
        .animation(Motion.fade, value: text)
    }
}

/// O nome inteiro digitado nao conferiu no toque do Continuar ou do Salvar.
struct WholeNameMiss: View {
    var body: some View {
        Text(String(localized: "O nome não confere com o que você colou. Se você digitou o que está na fonte, o endereço colado foi trocado: apague e copie de novo."))
            .typeStyle(.note).foregroundStyle(Palette.down)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Nas redes em que a caixa e parte do endereco, o desafio confere maiusculas e minusculas (`AddressPoisoning.caseMatters`).
struct CaseNote: View {
    var body: some View {
        Text(String(localized: "Maiúsculas e minúsculas contam.")).typeStyle(.note).foregroundStyle(Palette.inkMuted)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// O campo do trecho que o dono le na fonte e digita. So entra um caractere por vez, e o Colar do menu, o texto da camera e o
/// ditado ficam de fora: colar a area de transferencia, que um programa no computador pode ter trocado, dava a resposta
/// certa no nome inteiro de uma conta NEAR (revisao de seguranca, 08/11/2026). Previsao, correcao e as ferramentas de
/// escrita desligadas, como no campo da palavra (`WordInputField`).
struct ChallengeTextField: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let limit: Int
    let identifier: String
    /// O texto invisivel: as caixas por baixo mostram o digitado.
    var masked = false
    var placeholder = ""
    var fontSize: CGFloat = 20
    var weight: UIFont.Weight = .semibold

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextField {
        let field = ChallengeUITextField()
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        field.textContentType = nil
        field.keyboardType = .asciiCapable
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.inlinePredictionType = .no
        if #available(iOS 18.0, *) { field.writingToolsBehavior = .none }
        field.keyboardAppearance = .dark
        field.font = .monospacedSystemFont(ofSize: fontSize, weight: weight)
        field.accessibilityIdentifier = identifier
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        if field.text != text { field.text = text }
        field.textColor = masked ? .clear : UIColor(Palette.ink)
        field.tintColor = masked ? .clear : UIColor(Palette.accent)
        field.attributedPlaceholder = NSAttributedString(string: placeholder, attributes: [.foregroundColor: UIColor(Palette.inkDead)])
        field.isEnabled = context.environment.isEnabled
        if isFocused, !field.isFirstResponder, field.isEnabled {
            DispatchQueue.main.async { field.becomeFirstResponder() }
        } else if !isFocused, field.isFirstResponder {
            DispatchQueue.main.async { if field.isFirstResponder { field.resignFirstResponder() } }
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: ChallengeTextField

        init(_ parent: ChallengeTextField) { self.parent = parent }

        @objc func changed(_ field: UITextField) { parent.text = field.text ?? "" }

        /// Apagar sempre; digitar, um caractere sem espaco, ate o limite. Colar e a sugestao do teclado entram de uma vez.
        func textField(_ field: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
            if field.textInputMode?.primaryLanguage == "dictation" { return false }
            guard !string.isEmpty else { return true }
            guard string.count == 1, let character = string.first, !character.isWhitespace,
                  let current = field.text, let swapped = Range(range, in: current) else { return false }
            return current.replacingCharacters(in: swapped, with: string).count <= parent.limit
        }

        func textFieldDidBeginEditing(_ field: UITextField) {
            if !parent.isFocused { parent.isFocused = true }
        }

        func textFieldDidEndEditing(_ field: UITextField) {
            if parent.isFocused { parent.isFocused = false }
        }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            field.resignFirstResponder()
            return false
        }
    }
}

/// Sem Colar, sem texto da camera: o trecho e lido na fonte e digitado.
final class ChallengeUITextField: UITextField {
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if [#selector(paste(_:)), #selector(pasteAndMatchStyle(_:)), #selector(captureTextFromCamera(_:))].contains(action) { return false }
        return super.canPerformAction(action, withSender: sender)
    }
}

/// O campo do endereco (ou do memo) colado enquanto um desafio esta na tela: escondido e so
/// leitura, porque a resposta se leria nele. "Editar" desfaz o desafio e devolve o campo,
/// vazio (segunda revisao dos enderecos parecidos).
struct HiddenAddressField: View {
    var fill: Color = Palette.body
    var buttonFill: Color = Palette.rail
    var identifier = "editar-endereco"
    let edit: () -> Void

    var body: some View {
        HStack(spacing: Space.sm) {
            Image(systemName: "eye.slash").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.inkSoft)
            Text(String(localized: "Escondido enquanto você confere"))
                .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Space.xs)
            Button(action: edit) {
                Text(String(localized: "Editar")).typeStyle(.label).foregroundStyle(Palette.ink)
                    .padding(.horizontal, Space.sm).frame(height: 34)
                    .background(Capsule(style: .continuous).fill(buttonFill))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(identifier)
        }
        .padding(.leading, Space.md).padding(.trailing, Space.xs).padding(.vertical, Space.xs)
        .frame(minHeight: Height.field)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(fill)
            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Palette.edge, lineWidth: 1)))
    }
}

/// Endereco M da Stellar da mesma conta de um conhecido, com outro ID (revisao dos
/// enderecos parecidos, B-6), no envio e ao salvar contato. O ID do colado fica escondido,
/// no endereco e no rotulo, e o do conhecido a vista: o dono digita o numero do ID que quem
/// vai receber mostra (ou os 6 ultimos caracteres, lidos onde copiou), e a resposta nao
/// sai da tela.
struct OtherIDCheck: View {
    let pasted: String
    let known: AddressPoisoning.SameAccount
    let knownLabel: String
    @Binding var check: String
    var field: Color = Palette.body
    var identifier = "conferir-id-endereco"
    @State private var focused = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Banner(kind: .caution, title: String(localized: "Mesma conta de um endereço que você já usou, com outro ID"),
                   message: String(localized: "Confira o ID com quem vai receber."))
            MarkedAddress(label: String(localized: "Você colou"), address: pasted, segment: AddressPoisoning.muxedIDSegment(pasted), masked: true)
            MarkedAddress(label: String(localized: "\(knownLabel) · ID \(String(known.knownID))"), address: known.known,
                          segment: AddressPoisoning.muxedIDSegment(known.known))
            Text(String(localized: "Para seguir, digite o número do ID que quem vai receber mostra, ou os 6 últimos caracteres do endereço, lendo onde você o copiou."))
                .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
            // Um caractere por vez e sem Colar, como as caixas: o ID e lido na fonte (revisao de seguranca, 08/11/2026). Ate 20, o maior ID.
            ChallengeTextField(text: $check, isFocused: $focused, limit: 20, identifier: identifier,
                               placeholder: String(localized: "Número do ID"), fontSize: 16, weight: .medium)
                .padding(Space.sm)
                .background(RoundedRectangle(cornerRadius: Radius.chip, style: .continuous).fill(field))
                .frame(maxWidth: 220, alignment: .leading)
        }
    }
}

/// De onde o dono conhece um endereco, dito no aviso de endereco parecido (auditoria 4,
/// C7-07): "voce ja pagou" e "salvo, nunca recebeu" pesam diferente, e o contato salvo sem
/// nenhum envio nao pode parecer historico.
enum KnownAddress {
    /// As redes em que este endereco e o mesmo, esta primeiro: na familia EVM, todas as EVM; nas outras, so esta.
    static func sameAddressChainIDs(_ chain: Chain) -> [String] {
        chain.family == .evm ? [chain.id] + Chain.evmChains.map(\.id).filter { $0 != chain.id } : [chain.id]
    }

    /// Para onde a carteira ja enviou, nesta rede e nas de mesmo endereco. So para o aviso de endereco PARECIDO: o de
    /// primeiro envio le `sentTo[chain.id]`, desta rede, e uma rede EVM nunca conta como "ja enviou" por outra.
    @MainActor
    static func sentAcross(_ chain: Chain, session: AppSession) -> [String] {
        sameAddressChainIDs(chain).flatMap { session.metadata.sentTo[$0] ?? [] }
    }

    /// Os contatos desta rede e das de mesmo endereco. So para o aviso de endereco PARECIDO e o rotulo dele.
    @MainActor
    static func contactsAcross(_ chain: Chain, session: AppSession) -> [Contact] {
        let contacts = session.metadata.contacts
        return sameAddressChainIDs(chain).flatMap { id in contacts.filter { $0.chainID == id } }
    }

    @MainActor
    static func label(_ address: String, chain: Chain, session: AppSession, history: [String] = []) -> String {
        // Na familia EVM, o pago noutra rede EVM tambem: o aviso de parecido compara com eles.
        let sent = sentAcross(chain, session: session)
        if sent.contains(address) || history.contains(address) { return String(localized: "Você já pagou") }
        if let wallet = session.metadata.wallets.first(where: {
            $0.signs && $0.tronForeignControl != true && $0.foreignControl(on: chain) == nil && $0.controlChecked(on: chain) && $0.account(chain)?.address == address
        }) {
            return String(localized: "Sua carteira \(wallet.name)")
        }
        // Esta rede primeiro (`contactsAcross`).
        if let contact = contactsAcross(chain, session: session).first(where: { $0.address == address }) {
            return String(localized: "Salvo como \(contact.name), nunca recebeu daqui")
        }
        return String(localized: "Você já usou")
    }
}

/// Texto que parece a senha de uma carteira (12 palavras ou mais, separadas por espaco,
/// virgula, ponto e virgula ou hifen): nunca vai para um campo de endereco, por colar,
/// digitar ou ler QR (revisao do envio da auditoria 4, B-8).
/// A chave privada colada (WIF, xprv, a semente da Stellar ou da XRPL, a chave da Solana) tem o mesmo destino
/// (`PrivateKeyGuard`, revisao de seguranca, 09/11/2026).
enum PhraseGuard {
    /// Tambem o pedaco da frase (seis palavras seguidas, ou unidas por ponto, que na NEAR e um nome valido e ia ao RPC), o
    /// SeedQR digitado e os 64 hexadecimais com rotulo de chave (revisao de seguranca, 09/11/2026).
    static func looksLikePhrase(_ text: String) -> Bool {
        PrivateKeyGuard.looksLikeSecretInAddressField(text)
    }

    static func message(for text: String) -> String {
        PrivateKeyGuard.looksLikePrivateKey(text) || PrivateKeyGuard.looksLikeLabeledHexKey(text) ? keyMessage : wordsMessage
    }

    static var wordsMessage: String {
        String(localized: "Este código traz as palavras de uma senha de carteira, não um endereço. Quem tem essas palavras tem o saldo: não mostre a ninguém.")
    }

    static var keyMessage: String {
        String(localized: "Isto parece uma chave privada, não um endereço. Quem tem essa chave tem o saldo: não mostre a ninguém.")
    }

    /// O segredo num campo de endereco desta rede, com o aviso dele: a frase, a chave, ou os 64 hexadecimais que aqui nao sao
    /// endereco (a chave da MetaMask ou da TronLink, `PrivateKeyGuard.looksLikeHexKey`). Sem rede, o endereco so de observacao.
    static func secretMessage(_ text: String, on chain: Chain?) -> String? {
        if looksLikePhrase(text) { return message(for: text) }
        if PrivateKeyGuard.looksLikeHexKey(text, on: chain) {
            return String(localized: "Isto parece uma chave privada ou o código de uma transação, não um endereço. Se for uma chave, não mostre a ninguém.")
        }
        return nil
    }

    /// O campo da tag, do memo ou do comentario com um segredo: o que vai ali fica publico na rede. A regra das 12 palavras
    /// soltas fica so no campo do endereco: aqui ela apagava qualquer comentario comprido (revisao de seguranca, 09/11/2026).
    static func tagHasSecret(_ text: String) -> Bool {
        PrivateKeyGuard.publicTextHasSecret(text)
    }

    static var tagMessage: String {
        String(localized: "Este campo tinha uma frase ou uma chave de carteira, e foi apagado. O que vai aqui fica público na rede.")
    }
}

/// A Escalibur Cold assina em minutos (revisao no aparelho e dois toques): Tron, XRP e Stellar levam um prazo maior. So no
/// Debug, como toda a fria; no Release nao existe carteira fria e o prazo e sempre o curto.
private func sendSigningWindow(_ wallet: WalletMeta) -> SigningWindow {
    return wallet.isCold ? .coldDevice : .immediate
}
