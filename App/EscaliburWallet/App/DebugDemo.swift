#if DEBUG
import AVFoundation
import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import SwiftUI

/// Conferencia visual no simulador, so em compilacao de depuracao.
///
/// `-demo` cadastra um PIN de teste e importa a carteira publica de teste do BIP-39
/// ("abandon ... about", que qualquer pessoa conhece e que ninguem deve usar), pelos
/// mesmos caminhos do app. `-tela <nome>` abre uma tela direto. verificar.sh confere
/// que nada disto existe num build de distribuicao.
enum DebugDemo {
    static let pin = "111111"
    static let phrase = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"

    static var arguments: [String] { ProcessInfo.processInfo.arguments }
    static var enabled: Bool { arguments.contains("-demo") }

    /// `-tela limite-sem-sonda` (15/12/2026): a resposta dos livros para o par, fixada sem rede. A Polygon nao tem a sonda da
    /// taxa na carteira (sem o roteador v2 em `EVMSellSimulation.routers`) (`TradeStateReader.transferProbeAvailable`); a CoW, aqui, "sem resposta", o caminho que da
    /// `transferFeeUncheckable` no motor.
    static var limitSupport: LimitOrderPairSupport? {
        enabled && screen == "limite-sem-sonda" ? .transferFeeUncheckable : nil
    }
    /// Um token de exemplo fora da lista na Polygon (o contrato e de exemplo; nada e lido nem assinado).
    static let unlistedPolygon = Asset(chainID: "polygon", kind: .token(contract: "0x7a1b2c3d4e5f60718293a4b5c6d7e8f901a2b3c4"), symbol: "DEMO",
                                         name: "Demo Token", decimals: 18, coingeckoID: nil, isStablecoin: false, origin: .discovered)

    /// `-sem-outra-chave` (so junto com `-demo`): a carteira de teste conta como conferida e limpa em todas as redes. Na rede
    /// de verdade, outras pessoas controlam varias contas dela (o contrato EIP-7702 na Ethereum, que fecha todas as EVM, outra
    /// chave no XRP Ledger, o dono trocado na Solana e na Tron), e os testes que precisam do endereco nunca passariam. So na
    /// memoria desta sessao (`AppSession.debugCleanDemoControl`): nada disto vai para o disco, e outra carteira nao muda.
    static var foreignControlClean: Bool { enabled && arguments.contains("-sem-outra-chave") }

    /// `-rede-gravada <pasta>` (so junto com `-demo`): a lista do Mercado, as redes de uma moeda (`CoinSearchStore.coin`), a
    /// cotacao do bitcoin em cada moeda (`Portfolio.bitcoinPrices`) e o detalhe da pagina da moeda (`MarketFacts`) leem as respostas gravadas do CoinGecko e do CoinPaprika
    /// na pasta (App/EscaliburWalletUITests/Fixtures/rede-gravada), e nao a rede: os testes de interface que dependem delas
    /// nao caem quando a cota publica dos dois acaba neste Mac. So o transporte muda: o HTTPClient (a lista de hosts, o teto
    /// da resposta), a leitura e as conferencias sao as de sempre, nos bytes gravados. Qualquer outro pedido por este cliente falha como sem internet (`RecordedNetwork`).
    static let recordedNetwork: HTTPClient? = {
        guard enabled, RecordedNetwork.folder != nil else { return nil }
        return HTTPClient.debugReplacingTransport(with: RecordedNetwork.self)
    }()

    /// O Mercado das respostas gravadas: um so na sessao, com o cache dele, como o `MarketService.shared`.
    static let recordedMarket: MarketService? = recordedNetwork.map { MarketService(client: $0) }

    /// A conta EVM da frase de teste (m/44'/60'/0'/0/0), a mesma nas fixtures dos testes do app. A carteira de teste e a que tem
    /// esta conta: a importada pelo `-demo` e a fria do `-fria`, que leva as contas dela.
    static let evmAddress = "0x9858effd232b4033e47d90003d41ec34ecaeda94"

    static func isDemoWallet(_ wallet: WalletMeta) -> Bool {
        wallet.accounts.contains { Chain.find($0.chainID)?.family == .evm && $0.address.lowercased() == evmAddress }
    }

    /// Espera a Carteira assentar antes de abrir uma tela por cima: apresentada durante a
    /// troca da abertura para as abas, a tela as vezes nao abria (testes de interface).
    static func settle() async {
        try? await Task.sleep(for: .milliseconds(1_200))
    }

    /// `-rolar-leitura`: a tela rola ate a leitura do contrato (id "leitura"), com o que vem logo acima dela.
    @MainActor
    static func scrollToReading(_ proxy: ScrollViewProxy) async {
        guard arguments.contains("-rolar-leitura") else { return }
        try? await Task.sleep(for: .milliseconds(1_500))
        proxy.scrollTo("leitura", anchor: .bottom)
    }

    /// `-tela moeda-comprar` e `-tela moeda-vender`: a acao que a pagina da moeda aberta faz sozinha, uma vez (15/12/2026).
    enum CoinAction { case buy, sell }
    @MainActor static var pendingCoinAction: CoinAction?

    /// `-moeda <id do CoinGecko>`: a moeda do `-tela moeda-comprar` e do `moeda-vender` (sem ele, a Kishu Inu).
    static var coinID: String {
        guard let index = arguments.firstIndex(of: "-moeda"), arguments.indices.contains(index + 1) else { return "kishu-inu" }
        return arguments[index + 1]
    }

    static var screen: String? {
        guard let index = arguments.firstIndex(of: "-tela"), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    /// `-pagina <n>`: a pagina em que um passo a passo abre.
    static var page: Int {
        guard let index = arguments.firstIndex(of: "-pagina"), arguments.indices.contains(index + 1) else { return 0 }
        return Int(arguments[index + 1]) ?? 0
    }

    /// `-envelope <caminho>`: arquivo que `-tela abrir` ja carrega.
    static var envelopeURL: URL? {
        guard let index = arguments.firstIndex(of: "-envelope"), arguments.indices.contains(index + 1) else { return nil }
        return URL(fileURLWithPath: arguments[index + 1])
    }

    // MARK: Voz

    /// `-voz-frase <texto>`: a confirmacao por voz ja ligada com esta frase de teste.
    @MainActor
    static func enrollVoice(_ session: AppSession) throws {
        guard let index = arguments.firstIndex(of: "-voz-frase"), arguments.indices.contains(index + 1) else { return }
        let salt = Hex.encode(Array("sal-de-teste-voz".utf8))
        session.metadata.voicePhraseSalt = salt
        session.metadata.voicePhraseHash = VoiceGate.digest(arguments[index + 1], salt: salt)
        session.metadata.settings.voice.enabled = true
        session.metadata.settings.voice.clearLock()
        try session.persist()
    }

    /// `-voz-audio a.m4a,b.m4a`: cada escuta toca o proximo arquivo no lugar do
    /// microfone, em tempo real, e depois silencio ate a escuta parar. O simulador nao
    /// tem quem fale; assim o caminho inteiro do reconhecedor roda nele.
    @MainActor private static var voiceAudioIndex = 0

    @MainActor
    static func nextVoiceAudio() -> URL? {
        guard let index = arguments.firstIndex(of: "-voz-audio"), arguments.indices.contains(index + 1) else { return nil }
        let files = arguments[index + 1].split(separator: ",").map { URL(fileURLWithPath: String($0)) }
        guard !files.isEmpty else { return nil }
        defer { voiceAudioIndex += 1 }
        return files[voiceAudioIndex % files.count]
    }

    final class VoiceFeed: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        var isStopped: Bool { lock.withLock { stopped } }
        func stop() { lock.withLock { stopped = true } }
    }

    /// O arquivo e o bloco do microfone, para a thread que toca.
    private final class VoiceSource: @unchecked Sendable {
        let file: AVAudioFile
        let tap: AVAudioNodeTapBlock
        init(file: AVAudioFile, tap: @escaping AVAudioNodeTapBlock) { self.file = file; self.tap = tap }
    }

    nonisolated static func feedVoice(_ url: URL, tap: @escaping AVAudioNodeTapBlock) -> VoiceFeed? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let feed = VoiceFeed()
        Thread.detachNewThread(feedBlock(VoiceSource(file: file, tap: tap), feed))
        return feed
    }

    /// Roda numa thread propria, como o microfone: 300 ms de silencio, o arquivo, e
    /// silencio de novo, em pedacos de 100 ms.
    nonisolated private static func feedBlock(_ source: VoiceSource, _ feed: VoiceFeed) -> @Sendable () -> Void {
        {
            let format = source.file.processingFormat
            let chunk = AVAudioFrameCount(format.sampleRate / 10)
            var sent: AVAudioFramePosition = 0
            let lead = AVAudioFramePosition(format.sampleRate * 0.3)
            while !feed.isStopped {
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return }
                let playing = sent >= lead && source.file.framePosition < source.file.length
                if !playing || (try? source.file.read(into: buffer, frameCount: chunk)) == nil || buffer.frameLength == 0 {
                    buffer.frameLength = chunk
                    for channel in 0..<Int(format.channelCount) {
                        buffer.floatChannelData?[channel].update(repeating: 0, count: Int(chunk))
                    }
                }
                source.tap(buffer, AVAudioTime(sampleTime: sent, atRate: format.sampleRate))
                sent += AVAudioFramePosition(buffer.frameLength)
                Thread.sleep(forTimeInterval: Double(buffer.frameLength) / format.sampleRate)
            }
        }
    }

    static func securePIN() -> SecureBytes {
        let bytes = SecureBytes(capacity: 6)
        bytes.replaceAll(with: Array(pin.utf8))
        return bytes
    }

    @MainActor
    static func prepare(session: AppSession, router: Router, portfolio: Portfolio? = nil) async {
        // `-experimento-se`: o experimento da chave do Secure Enclave com senha de
        // aplicativo, sem demo, sem PIN e sem tocar o cofre. O resultado vai para
        // Documents/experimento-se.txt, que se le pelo devicectl.
        // `-contar-chaves-se`: so leitura, para o iPhone do dono. Quantas chaves cada etiqueta do cofre tem, so pelos
        // atributos, sem usar, criar nem apagar chave nenhuma. Vai para Documents/chaves-se.txt. Vem antes do
        // experimento: com os dois argumentos juntos, so a contagem roda, e o experimento nunca.
        if ProcessInfo.processInfo.arguments.contains("-contar-chaves-se") {
            let lines = await Task.detached { EnclaveSpike.countVaultKeys() }.value
            let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("chaves-se.txt")
            try? (lines.joined(separator: "\n") + "\n").data(using: .utf8)?.write(to: url, options: .atomic)
            return
        }
        // O experimento so roda no app de teste (o `EnclaveSpike.run` confere o identificador e recusa no de verdade).
        if ProcessInfo.processInfo.arguments.contains("-experimento-se") {
            let lines = await Task.detached { EnclaveSpike.run() }.value
            let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("experimento-se.txt")
            try? (lines.joined(separator: "\n") + "\n").data(using: .utf8)?.write(to: url, options: .atomic)
            return
        }
        // `-estado-pin`: o formato do slot do PIN, so lido (sem PIN, sem demo, sem gastar
        // tentativa), para conferir a migracao no aparelho e no teste de atualizacao.
        defer {
            if ProcessInfo.processInfo.arguments.contains("-estado-pin") {
                let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("estado-pin.txt")
                try? "\(KeyServices.root.pinSlotFormat.map(String.init) ?? "nenhum")\n".data(using: .utf8)?.write(to: url, options: .atomic)
            }
        }
        guard enabled else { return }
        do {
            if session.phase == .onboarding {
                try await session.setUpPIN(securePIN())
            } else if session.phase == .locked {
                try await session.unlock(pin: securePIN())
            }
            if session.metadata.wallets.isEmpty {
                // `-vazia`: uma carteira nova, sorteada agora, sem saldo nenhum.
                let secret = arguments.contains("-vazia")
                    ? try WalletSecret.from(phrase: BIP39.generate(wordCount: 12), language: .english)
                    : try WalletSecret.from(phrase: BIP39.canonical(phrase), language: .english)
                // `-sem-copia`: carteira criada aqui e ainda sem copia, para as telas que
                // pedem gravar a senha antes de receber.
                let withoutBackup = arguments.contains("-sem-copia")
                _ = try await session.addWallet(
                    secret: secret, name: String(localized: "Carteira principal"), origin: withoutBackup ? .created : .importedPhrase, wordCount: 12,
                    backupConfirmed: !withoutBackup, credential: .pin(securePIN())
                )
            }
            try enrollVoice(session)
            await ColdDemo.prepare(session)
            // `-calculadora`: o modo calculadora ligado sem o Face ID e sem trocar o icone (o simulador
            // nao confere rosto de verdade), com o bloqueio em "Assim que sair do app". So a marca
            // do cofre, gravada direto no chaveiro do simulador; o app abre travado na calculadora.
            if arguments.contains("-calculadora") {
                KeyServices.debugMarkCalculatorMode()
                session.metadata.settings.autoLockSeconds = 0
                try? session.persist()
                session.refreshCalculatorMode()
                // `-tela calculadora` (e `calculadora-aviso`, com a tela do Face ID que mudou): ja travado.
                if screen?.hasPrefix("calculadora") == true { session.lock() }
            }
            switch screen {
            // `-tela esqueci`: o app travado, com a folha de Esqueci o PIN aberta (a LockView abre).
            case "esqueci": session.lock()
            // `-tela voz-conferir` (com `-voz-frase`): a folha de voz, como antes de
            // ver a senha da carteira.
            case "voz-conferir": Task { _ = await VoiceGate.shared.confirm(.reveal, session: session) }
            // `-tela editar-ordem`: a edicao de uma ordem limite de exemplo (0,5 ETH por 1.500 USDC
            // na Base, vencendo em 3 dias), sem a CoW: so o formulario preenchido.
            case "editar-ordem":
                if let usdc = TokenRegistry.tokens.first(where: { $0.chainID == "base" && $0.symbol == "USDC" }) {
                    let order = OpenOrder(id: "0x" + String(repeating: "ab", count: 56), chain: .base, sellAssetID: Asset.native(.base).id,
                                          buyAssetID: usdc.id, remainingSell: BigUInt(decimal: "500000000000000000")!,
                                          minimumBuy: BigUInt(1_500_000_000), expiresAt: Date().addingTimeInterval(3 * 86_400), sources: 2,
                                          cancellations: [.onchain])
                    router.limitEdit = LimitEdit(order: order, via: .onchain, sell: .native(.base), buy: usdc)
                    router.tradeMode = .limit
                    router.tab = .trade
                }
            // `-tela passphrase-envio`: a folha da passphrase antes de mover saldo, com a folga.
            case "passphrase-envio":
                if let wallet = session.selectedWallet { Task { await PassphraseGate.shared.ask(wallet)?.wipe() } }
            // `-tela moeda-comprar` e `-tela moeda-vender` (`-moeda <id>`, sem ele a Kishu Inu): a aba Trocar deixada no Limite,
            // depois a pagina da moeda no Mercado, que toca sozinha no Comprar ou no Vender (`pendingCoinAction`). Com
            // `-antes-ponte`, a aba deixada na Ponte. No vender, um saldo de exemplo da moeda na rede dela, so na tela (15/12/2026).
            case "moeda-comprar", "moeda-vender":
                router.tab = .trade
                router.tradeMode = arguments.contains("-antes-ponte") ? .bridge : .limit
                if let asset = CoinTrade.asset(for: coinID), let chain = asset.chain {
                    if screen == "moeda-vender" {
                        portfolio?.debugHoldings[chain.id] = [Holding(asset: asset, amount: BigUInt(1_500_000) * BigUInt.power(of: 10, asset.decimals))]
                    }
                    let result = CoinSearchResult(id: coinID, symbol: asset.symbol, name: asset.name, rank: nil, image: nil)
                    Task { @MainActor in
                        await settle()
                        await settle()
                        pendingCoinAction = screen == "moeda-vender" ? .sell : .buy
                        router.tab = .market
                        router.marketPath.append(result)
                    }
                }
            // `-tela todas` (e `todas-receber`, `todas-enviar`, `todas-ativo`, `todas-trocar`, `todas-seletor`): "Todas as
            // carteiras" ligado, com quatro carteiras de exemplo sem endereco nenhum (nada a ler na rede) e o ultimo saldo delas
            // so na memoria (17/12/2026). `-tela carteiras-agrupar`: as mesmas carteiras, o seletor aberto e o botao tocado.
            // `-tela carteiras-livre`: so as carteiras de exemplo, na Carteira de uma carteira, e o app solto para usar.
            // `-tela carteiras-sair`: no modo, o seletor aberto, a lista aberta e a segunda carteira escolhida.
            case "todas", "todas-receber", "todas-enviar", "todas-ativo", "todas-trocar", "todas-seletor", "carteiras-agrupar",
                 "carteiras-livre", "carteiras-sair":
                DemoAllWallets.prepare(session, on: !["carteiras-agrupar", "carteiras-livre"].contains(screen))
            // `-tela todas-atividade`: o modo ligado, na Atividade de todas as carteiras de exemplo.
            case "todas-atividade":
                DemoAllWallets.prepare(session, on: true)
                router.tab = .activity
            case "mercado": router.tab = .market
            // `-tela moeda`: a pagina do bitcoin, pelo mesmo caminho do toque num alerta.
            case "moeda":
                router.tab = .market
                router.pendingCoinID = "bitcoin"
            case "trocar", "trocar-grande", "trocar-xrp", "trocar-recebe", "trocar-shina", "trocar-sem-comparacao": router.tab = .trade
            // `-tela trocar-usdt-bnb` com `-saldo-shib`: 1 milhao de SHIB de exemplo na Ethereum, so na tela, para a busca do que
            // comprar na BNB Chain achar a SHIB de la sem rede (revisao de privacidade de 10/12/2026).
            case "trocar-usdt-bnb":
                router.tab = .trade
                if arguments.contains("-saldo-shib"),
                   let shib = TokenRegistry.tokens.first(where: { $0.chainID == "ethereum" && $0.coingeckoID == "shiba-inu" }) {
                    portfolio?.debugHoldings["ethereum"] = [Holding(asset: shib, amount: BigUInt(1_000_000) * BigUInt.power(of: 10, 18))]
                }
            // `-tela ordens-gemea`: o modo Limite com as ordens abertas de exemplo (`DemoOpenOrders`), sem ler a rede.
            // `-tela limite-taxa-compra`, `limite-taxa-venda` e `limite-sem-sonda` (15/12/2026): o formulario e montado na
            // `TradeView`. Na venda, 1.500.000 KISHU de exemplo na Ethereum, so na tela. Com `-rolar-fim`, o aviso do livro a mostra.
            case "limite-taxa-compra", "limite-taxa-venda", "limite-sem-sonda":
                router.tab = .trade
                router.tradeMode = .limit
                if screen == "limite-taxa-venda",
                   let kishu = TokenRegistry.tokens.first(where: { $0.chainID == "ethereum" && $0.coingeckoID == "kishu-inu" }) {
                    portfolio?.debugHoldings["ethereum"] = [Holding(asset: kishu, amount: BigUInt(1_500_000) * BigUInt.power(of: 10, kishu.decimals))]
                }
                // Na compra, 1.000 USDT de exemplo na Ethereum; sem a sonda, 1.000 USDC de exemplo na Polygon (so na tela).
                if screen == "limite-taxa-compra", let usdt = TokenRegistry.tokens.first(where: { $0.chainID == "ethereum" && $0.symbol == "USDT" }) {
                    portfolio?.debugHoldings["ethereum"] = [Holding(asset: usdt, amount: BigUInt(1_000_000_000))]
                }
                if screen == "limite-sem-sonda", let usdc = TokenRegistry.tokens.first(where: { $0.chainID == "polygon" && $0.symbol == "USDC" }) {
                    portfolio?.debugHoldings["polygon"] = [Holding(asset: usdc, amount: BigUInt(1_000_000_000))]
                }
            // `-tela carteira-desatualizada -estado precos|precos-sem-fonte|nao-lidas` (15/12/2026), so na tela: `precos`, 100 ETH
            // e 1.250 USDC de exemplo com a ultima cotacao conhecida do ETH de 2 horas atras (a fonte respondeu pelo resto);
            // `precos-sem-fonte`, os mesmos saldos com a leitura de precos sem resposta e toda cotacao conhecida de 2 horas atras.
            // Desde 16/12/2026 nenhum dos dois mostra aviso, relogio nem tom apagado (decisao do dono). `nao-lidas`, 20 wstETH
            // de exemplo na Arbitrum, na Base e na Polygon como "ultimo saldo conhecido" (nao lido agora): a linha apagada e o
            // aviso com as redes. `-redes 2`: so Arbitrum e Base.
            case "carteira-desatualizada":
                router.tab = .wallet
                if DemoContractReading.argument("-estado") == "nao-lidas" {
                    let chains = DemoContractReading.argument("-redes") == "2" ? ["arbitrum", "base"] : ["arbitrum", "base", "polygon"]
                    for chainID in chains {
                        if let wst = TokenRegistry.tokens.first(where: { $0.chainID == chainID && $0.coingeckoID == "wrapped-steth" }) {
                            portfolio?.debugCarried[chainID] = [Holding(asset: wst, amount: BigUInt(20) * BigUInt.power(of: 10, wst.decimals))]
                        }
                    }
                } else {
                    portfolio?.debugShown["ethereum"] = [Holding(asset: .native(.ethereum), amount: BigUInt(100) * BigUInt.power(of: 10, 18))]
                    if let usdc = TokenRegistry.tokens.first(where: { $0.chainID == "base" && $0.symbol == "USDC" }) {
                        portfolio?.debugShown["base"] = [Holding(asset: usdc, amount: BigUInt(1_250_000_000))]
                    }
                    portfolio?.debugQuoteAges["ethereum"] = 2 * 3_600
                    if DemoContractReading.argument("-estado") == "precos-sem-fonte" { portfolio?.debugPriceSourceSilent = true }
                }
            case "ordens-em-troca":
                router.tab = .trade
                router.tradeMode = .limit
            // `-tela ordens-trocas`: o cartao das trocas na lista de ordens (16/12/2026): tres ordens canceladas esperando ser
            // recriadas (uma conferindo) e duas que nao foram recriadas, com o motivo. So na memoria, sem rede.
            case "ordens-trocas":
                router.tab = .trade
                router.tradeMode = .limit
                if let wallet = session.selectedWallet,
                   let usdc = TokenRegistry.tokens.first(where: { $0.chainID == "base" && $0.symbol == "USDC" }),
                   let weth = TokenRegistry.tokens.first(where: { $0.chainID == "base" && $0.symbol == "WETH" }),
                   let cbbtc = TokenRegistry.tokens.first(where: { $0.chainID == "base" && $0.symbol == "cbBTC" }) {
                    func record(_ index: Int, buy: Asset, sold: UInt64, minimum: BigUInt, venue: LimitOrderVenue) -> LimitRenewal {
                        let old = "0x" + String(repeating: String(format: "%02x", 0xa0 + index), count: 56)
                        var item = LimitRenewal(orderID: LimitRenewal.replacementPrefix + old, walletID: wallet.id, chainID: Chain.base.id,
                                                sellAssetID: usdc.id, buyAssetID: buy.id, amountIn: BigUInt(sold) * BigUInt(1_000_000),
                                                minimumOut: minimum, validFor: 30 * 86_400, expiresAt: Date().addingTimeInterval(30 * 86_400),
                                                venue: venue)
                        item.replacement = LimitRenewal.Replacement(oldOrderID: old, oldVenue: .cow, shownSold: 0)
                        return item
                    }
                    var waiting = [record(1, buy: weth, sold: 1_000, minimum: BigUInt(400_000_000_000_000_000), venue: .cow),
                                   record(2, buy: weth, sold: 250, minimum: BigUInt(100_000_000_000_000_000), venue: .both),
                                   record(3, buy: cbbtc, sold: 500, minimum: BigUInt(500_000), venue: .cow)]
                    // `-estado desistir` e `desistir-confirmar` (auditoria 6 de 18/12/2026, I5): a primeira com uma tentativa de dois
                    // dias atras que a rede nao soube dizer, com o "Desistir" (e a confirmacao aberta).
                    let givingUp = ["desistir", "desistir-confirmar"].contains(DemoContractReading.argument("-estado") ?? "")
                    if givingUp {
                        waiting[0].replacement?.attemptedOrderIDs = ["0x" + String(repeating: "b1", count: 56)]
                        waiting[0].replacement?.attemptedAt = Date().addingTimeInterval(-2 * 86_400)
                        // Auditoria 7, LOW-1: a rede sem resposta desde a primeira leitura, ha mais de um dia.
                        waiting[0].replacement?.presenceUnknownSince = Date().addingTimeInterval(-2 * 86_400 + 600)
                    }
                    // `-estado desistido` (auditoria 8 de 18/12/2026, F2): a mesma troca depois do "Desistir": fora das em curso, e na
                    // lista das que nao foram renovadas, com o motivo e sem "Criar de novo".
                    let gaveUp = DemoContractReading.argument("-estado") == "desistido"
                    var gaveUpRow: DroppedReplacement?
                    if gaveUp {
                        var given = waiting.removeFirst()
                        given.replacement?.attemptedOrderIDs = ["0x" + String(repeating: "b1", count: 56)]
                        given.replacement?.attemptedAt = Date().addingTimeInterval(-2 * 86_400)
                        // A mais antiga da lista: fica no fim do cartao, a vista com `-rolar-fim`.
                        gaveUpRow = DroppedReplacement(record: given, reason: LimitRenewalCenter.gaveUpNotice, at: Date().addingTimeInterval(-120),
                                                       oldState: RenewOldOrderState.of(verdict: LimitRenewalCenter.gaveUpNotice).rawValue, gaveUp: true)
                    }
                    session.metadata.limitRenewals = (session.metadata.limitRenewals ?? []) + waiting
                    // Pedido do dono de 17/12/2026: uma das que nao foram renovadas compra um token fora da lista (o DEGEN na Base),
                    // conhecido so pela lista dos ja negociados (na memoria), para a linha mostrar a moeda e o valor dele.
                    let degen = Asset(chainID: Chain.base.id, kind: .token(contract: "0x4ed4E862860beD51a9570b96d89aF5E1B0Efefed"),
                                      symbol: "DEGEN", name: "Degen", decimals: 18, coingeckoID: nil, isStablecoin: false, origin: .discovered)
                    session.metadata.tradedAssets = [degen] + (session.metadata.tradedAssets ?? []).filter { $0.id != degen.id }
                    session.metadata.droppedReplacements = [
                        DroppedReplacement(record: record(4, buy: weth, sold: 300, minimum: BigUInt(110_000_000_000_000_000), venue: .cow),
                                           reason: CancellationWait.replacementExpired, at: Date(),
                                           oldState: RenewOldOrderState.of(verdict: CancellationWait.replacementExpired).rawValue),
                        DroppedReplacement(record: record(5, buy: degen, sold: 120, minimum: BigUInt(40_000) * BigUInt(1_000_000_000_000_000_000), venue: .cow),
                                           reason: CancellationWait.replacementUnproven, at: Date().addingTimeInterval(-60)),
                    ] + (gaveUpRow.map { [$0] } ?? [])
                    LimitRenewalCenter.shared.previewReplacements(checking: [waiting[waiting.count - 1].replacement?.oldOrderID.lowercased() ?? ""],
                                                                  stuck: givingUp ? [waiting[0].orderID] : [])
                }
            case "limite", "limite-xrp", "limite-recebe", "limite-compra", "limite-venda", "limite-bnb", "limite-compra-bnb", "ordens-gemea":
                router.tab = .trade
                router.tradeMode = .limit
                // `-tela ordens-gemea -saldo-ponte`: os 1.250 USDC de exemplo na Base tambem aqui, so na tela, para o livre da
                // troca descontar as ordens de exemplo (14/12/2026).
                if screen == "ordens-gemea", arguments.contains("-saldo-ponte"),
                   let usdc = TokenRegistry.tokens.first(where: { $0.chainID == "base" && $0.symbol == "USDC" }) {
                    portfolio?.debugHoldings["base"] = [
                        Holding(asset: usdc, amount: BigUInt(1_250_000_000)),
                        Holding(asset: .native(.base), amount: BigUInt(5) * BigUInt.power(of: 10, 16)),
                    ]
                }
            // `-tela editar-compra`: a edicao de uma ordem de compra de exemplo (1.000 USDT por no minimo
            // 0,338983050847457628 ETH na Ethereum, o preco de 2.950 USDT por ETH), sem a CoW.
            case "editar-compra":
                if let usdt = TokenRegistry.tokens.first(where: { $0.chainID == "ethereum" && $0.symbol == "USDT" }) {
                    let order = OpenOrder(id: "0x" + String(repeating: "cd", count: 56), chain: .ethereum, sellAssetID: usdt.id,
                                          buyAssetID: Asset.native(.ethereum).id, remainingSell: BigUInt(1_000_000_000),
                                          minimumBuy: BigUInt(decimal: "338983050847457628")!, expiresAt: Date().addingTimeInterval(3 * 86_400),
                                          sources: 2, cancellations: [.onchain])
                    router.limitEdit = LimitEdit(order: order, via: .onchain, sell: usdt, buy: .native(.ethereum))
                    router.tradeMode = .limit
                    router.tab = .trade
                }
            // `-tela refazer`: a pergunta de refazer uma ordem limite vencida (ETH por
            // USDC na Base, 40% ja tinha saido), sem rede.
            case "refazer":
                router.tab = .trade
                router.tradeMode = .limit
                if let wallet = session.selectedWallet, let usdc = TokenRegistry.tokens.first(where: { $0.chainID == "base" && $0.symbol == "USDC" }) {
                    let record = LimitRenewal(
                        orderID: "0x00", walletID: wallet.id, chainID: "base", sellAssetID: Asset.native(.base).id, buyAssetID: usdc.id,
                        amountIn: BigUInt(1) * BigUInt.power(of: 10, 18), minimumOut: BigUInt(2_000) * BigUInt.power(of: 10, 6),
                        validFor: 604_800, expiresAt: Date()
                    )
                    LimitRenewalCenter.shared.preview(DueRenewal(
                        record: record, chain: .base, sell: .native(.base), buy: usdc,
                        amountIn: BigUInt(6) * BigUInt.power(of: 10, 17), minimumOut: BigUInt(1_200) * BigUInt.power(of: 10, 6), filledFraction: 0.4
                    ))
                }
            // `-tela ponte`: a ponte em Trocar, com 250 USDC da Base para a Arbitrum cotados
            // ao vivo e uma ponte ja chegada na lista (sem rede).
            case "ponte":
                router.tab = .trade
                router.tradeMode = .bridge
                if let wallet = session.selectedWallet, let account = wallet.account(.base), let owner = try? EVMAddress(account.address),
                   let intent = try? BridgeIntent(owner: owner, asset: .usdc, from: .optimism, to: .base, amount: BigUInt(1_200_000_000)),
                   let quote = try? BridgeValidator.cctp(intent, route: .cctpStandard, fees: CCTPFees(
                       fast: nil, standard: .init(protocolBps: TradeDecimal("0")!, forwardFee: BigUInt(54_000))), fastAllowance: nil) {
                    var record = BridgeRecord(quote: quote, walletID: wallet.id, depositTxHash: "0x" + String(repeating: "ab", count: 32),
                                              now: Date().addingTimeInterval(-3_600))
                    record.state = .arrived
                    record.receivedAmount = quote.minimumReceived.decimalString
                    record.settledTxHash = "0x" + String(repeating: "cd", count: 32)
                    session.metadata.bridges = [record]
                }
                // `-saldo-ponte`: 1.250 USDC e 0,05 ETH de exemplo na Base, so na tela, para o fluxo
                // seguir ate a revisao (a carteira de teste nao tem saldo nas redes da ponte).
                if arguments.contains("-saldo-ponte"),
                   let usdc = TokenRegistry.tokens.first(where: { $0.chainID == "base" && $0.symbol == "USDC" }) {
                    portfolio?.debugHoldings["base"] = [
                        Holding(asset: usdc, amount: BigUInt(1_250_000_000)),
                        Holding(asset: .native(.base), amount: BigUInt(5) * BigUInt.power(of: 10, 16)),
                    ]
                }
            // `-tela ponte-tron`: a ponte em Trocar, 1.000 USDT da Ethereum para a Tron, cotados ao
            // vivo no contrato da Tether.
            case "ponte-tron":
                router.tab = .trade
                router.tradeMode = .bridge
            // `-tela token-grafico`: a pagina do BNB Frog Inu (fora da lista, com aviso do
            // CoinGecko), com o preco e o grafico pelo contrato, ao vivo.
            // `-tela detalhe-leitura -leitura <estado> -rolar-leitura`: a pagina de um token fora da lista, com o painel do
            // contrato e a leitura num estado fixo (`DemoContractReading.override`), rolada ate ela.
            case "detalhe-leitura":
                let demo = Asset(chainID: "base", kind: .token(contract: "0x64da67a12a46f1ddf337393e2da12ed0a507ad3d"), symbol: "DEMO",
                                 name: "Demo Token", decimals: 18, coingeckoID: nil, isStablecoin: false, origin: .discovered)
                Task { @MainActor in
                    router.walletPath.append(UnlistedHolding(asset: demo, amount: BigUInt(decimal: "1250000000000000000000")!, reasons: []))
                }
            case "token-grafico":
                let frog = Asset(chainID: "bnb", kind: .token(contract: "0x64da67a12a46f1ddf337393e2da12ed0a507ad3d"), symbol: "BNBFROG",
                                 name: "BNB Frog Inu", decimals: 9, coingeckoID: nil, isStablecoin: false, origin: .discovered)
                Task { @MainActor in
                    router.walletPath.append(UnlistedHolding(asset: frog, amount: BigUInt(decimal: "125000000000000000000")!, reasons: []))
                    // Depois que a carteira abriu (ela recarrega os precos guardados), com
                    // novas tentativas se o CoinGecko limitar.
                    for _ in 0..<8 {
                        try? await Task.sleep(for: .seconds(6))
                        if let quote = await MarketService.shared.tokenQuotes([frog], currency: session.metadata.settings.currency)[frog.id] {
                            portfolio?.debugSetTokenQuote(quote, for: frog.id)
                            break
                        }
                    }
                }
            // `-tela contratos-espera` e `-tela contratos-aba`: Contratos instalados na carteira empilhada na aba Ajustes, com a
            // barra de abas (`DemoSettingsPush`); a primeira parada antes de conferir, a segunda conferindo (14/12/2026).
            // `-tela contratos-conferindo`: a mesma, parada no meio da conferencia (16/12/2026).
            case "contratos-espera", "contratos-aba", "contratos-conferindo": router.tab = .settings
            // `-tela observada` e `-tela observada-vazia`: os ajustes de uma carteira so de observacao (`DemoObserved`).
            case "observada", "observada-vazia":
                DemoObserved.prepare(session)
                router.tab = .settings
            // `-tela limite-livre` e `-tela limite-livre-lendo`: o Limite vendendo os 1.250 USDC de exemplo na Base, so na tela.
            // Com as ordens abertas de exemplo (`DemoOpenOrders`), o livre desconta as tres (860 USDC, "o resto em ordens"); no
            // `-lendo`, a leitura das ordens nunca termina (`DemoOpenOrders.holdsReading`): a nota "lendo ordens abertas" e o
            // botao desligado (14/12/2026). O formulario e montado na `TradeView`.
            case "limite-livre", "limite-livre-lendo":
                router.tab = .trade
                router.tradeMode = .limit
                if let usdc = TokenRegistry.tokens.first(where: { $0.chainID == "base" && $0.symbol == "USDC" }) {
                    portfolio?.debugHoldings["base"] = [
                        Holding(asset: usdc, amount: BigUInt(1_250_000_000)),
                        Holding(asset: .native(.base), amount: BigUInt(5) * BigUInt.power(of: 10, 16)),
                    ]
                }
            // `-tela escolher-token -busca <texto>`: a troca de agora vendendo USDT na BNB Chain, com a lista do que comprar ja
            // aberta e o texto ja digitado (`TokenPickerSheet`). 1 milhao de SHIB de exemplo na Ethereum, so na tela, para a
            // sugestao "Shiba Inu · BNB Chain" sair da lista de dentro do app, sem rede. Com um contrato em `-busca`, as linhas
            // do contrato colado (14/12/2026). Com `-rede <rede>` (15/12/2026), vendendo USDC (ou USDT) daquela rede, e com 100
            // UNI de exemplo na Ethereum tambem, para a sugestao "Uniswap · Linea" (a ponte oficial da Uniswap na Linea).
            case "escolher-token":
                router.tab = .trade
                if let shib = TokenRegistry.tokens.first(where: { $0.chainID == "ethereum" && $0.coingeckoID == "shiba-inu" }) {
                    portfolio?.debugHoldings["ethereum"] = [Holding(asset: shib, amount: BigUInt(1_000_000) * BigUInt.power(of: 10, 18))]
                }
                if DemoContractReading.argument("-rede") != nil,
                   let uni = TokenRegistry.tokens.first(where: { $0.chainID == "ethereum" && $0.coingeckoID == "uniswap" }) {
                    portfolio?.debugHoldings["ethereum", default: []].append(Holding(asset: uni, amount: BigUInt(100) * BigUInt.power(of: 10, 18)))
                }
            case "atividade": router.tab = .activity
            case "ajustes": router.tab = .settings
            // `-tela envio-conferir`: "Conferir o endereco em todo envio" ligada, e um envio de XRP com o
            // destino colado, pedindo os 6 ultimos caracteres.
            case "envio-conferir":
                session.metadata.settings.confirmEveryAddress = true
                try? session.persist()
                Task { @MainActor in await settle(); router.present(.send(nil)) }
            // `-tela envio-conferir-near`: "Conferir o endereco em todo envio" ligada e o envio da NEAR aberto, para digitar um
            // nome letra a letra (revisao de seguranca, 09/11/2026).
            case "envio-conferir-near":
                session.metadata.settings.confirmEveryAddress = true
                try? session.persist()
                Task { @MainActor in
                    // O envio abre com o saldo da NEAR ja lido, como no `envio-revisao-near`.
                    for _ in 0..<40 {
                        if let near = Chain.all.first(where: { $0.id == "near" }), portfolio?.balance(near)?.holdings.isEmpty == false { break }
                        try? await Task.sleep(for: .seconds(1))
                    }
                    if let near = Chain.all.first(where: { $0.id == "near" }) { router.present(.send(.native(near))) }
                }
            // `-tela envio-revisao-near`: espera o saldo da NEAR chegar, para a revisao ter o ativo.
            case "envio-revisao-near":
                Task { @MainActor in
                    for _ in 0..<40 {
                        if let near = Chain.all.first(where: { $0.id == "near" }), portfolio?.balance(near)?.holdings.isEmpty == false { break }
                        try? await Task.sleep(for: .seconds(1))
                    }
                    router.present(.send(nil))
                }
            case "enviar", "envio-valor", "envio-revisao", "envio-enviando", "enviado", "envio-preso", "envio-revisao-desenho",
                 "envio-fria-revisao", "envio-fria-enviando":
                Task { @MainActor in await settle(); router.present(.send(nil)) }
            case "enviar-eth", "envio-incerto":
                Task { @MainActor in await settle(); router.present(.send(.native(.ethereum))) }
            default: break
            }
        } catch {
            assertionFailure("demo: \(error)")
        }
    }
}

/// `-tela lacrar` e `-tela abrir` abrem as telas de envelope por cima da carteira.
/// `-tela adicionar`, `-tela criar`, `-tela seguranca` e `-tela observar` abrem as
/// telas de carteira nova.
struct DemoEnvelopes: ViewModifier {
    @Environment(AppSession.self) private var session
    @State private var sealing: WalletMeta?
    @State private var opening = false
    @State private var newWallet: DemoNewWallet?
    @State private var voice = false
    @State private var alerts = false
    @State private var support = false
    @State private var hardened = false
    @State private var facePolicies = false
    @State private var qrScanner = false
    @State private var securityPage = false
    @State private var removing: WalletMeta?
    @State private var passphraseEntry: WalletMeta?
    /// `-tela passphrase-uso`: a busca de movimento numa carteira sorteada agora (nunca usada).
    /// `-tela passphrase-uso-demo`: a mesma busca na carteira da demonstracao.
    @State private var usageWallet: WalletMeta?
    /// `-tela bloquear`: a tela de "Bloquear as carteiras", com a animacao (nada e gravado).
    @State private var lockStory = false
    @State private var passphraseSteps = false
    @State private var progress = false
    @State private var reviewPreview = false
    @State private var animationPreview = false
    @State private var widgetPreview = false
    /// `-tela leitura-contrato -estado <lendo|vermelho|ambar|nao-testado|pouca-liquidez|pouca-liquidez-so|nada|verde|nada-neutro|
    /// nada-compra-maior|incompleto|erro|lista|adicionar-vermelho|grade>`.
    @State private var contractReading = false
    /// `-tela revisao-troca-leitura -estado <vermelho|ambar>` e `-tela revisao-envio-contrato`.
    @State private var tradeReading = false
    @State private var sendReading = false
    /// `-tela adicionar-leitura -leitura <estado> -rolar-leitura`: adicionar moeda com um contrato fora da lista na Base lido na rede
    /// e a leitura do contrato num estado fixo.
    @State private var addReading = false
    @State private var tradeStage: TradeReviewFlow.Stage?
    /// `-tela edicao-fria` e `-tela etapa2-conferindo` (auditoria 6 de 18/12/2026): a revisao da edicao com um plano de exemplo.
    @State private var editReview: DemoEditReview?
    /// `-tela contratos` e `-tela contratos-vazio`: Ajustes, Seguranca, Contratos instalados na carteira, com leituras de mentira.
    @State private var contracts = false
    /// `-tela contratos-remover`: a remocao de um contrato na Base, na revisao, com linhas de exemplo.
    @State private var contractRemoval: RemoveDelegationTarget?
    @State private var shown = false
    /// `-tela renovar-lote -estado <cancelar|aguardando|criar|enviando|resumo>`: a tela do "Renovar todas" em lote parada num
    /// estado de exemplo, sem rede e sem assinar nada (14/12/2026).
    @State private var renewBatch = false

    /// Uma carteira sorteada agora, so com os enderecos (nada e gravado): a que nunca foi usada.
    private static func throwawayWallet() throws -> WalletMeta {
        let secret = try WalletSecret.from(phrase: BIP39.generate(wordCount: 12), language: .english)
        defer { secret.wipe() }
        let (accounts, fingerprint) = try AccountDeriver.derive(secret)
        return WalletMeta(id: UUID(), name: "Sorteada", kind: .phrase(wordCount: 12), origin: .created, createdAt: .now,
                          accounts: accounts, fingerprint: fingerprint.hex, hasPassphrase: true, backupConfirmedAt: nil)
    }

    func body(content: Content) -> some View {
        content
            // `-tela voz`: Ajustes, Seguranca, Confirmacao por voz.
            .fullScreenCover(isPresented: $voice) { NavigationStack { VoiceSettingsView() } }
            // `-tela suporte`: Ajustes, Suporte. `-tela sobre`: Ajustes, Sobre.
            .fullScreenCover(isPresented: $support) { NavigationStack { DebugDemo.screen == "sobre" ? AnyView(AboutView()) : AnyView(SupportView()) } }
            // `-tela alertas`: Ajustes, Alertas de preco.
            .fullScreenCover(isPresented: $alerts) { NavigationStack { PriceAlertsView() } }
            // `-tela reforcado`: Ajustes, Seguranca, Super Security.
            .fullScreenCover(isPresented: $hardened) { NavigationStack { HardenedModeView() } }
            // `-tela seguranca`: Ajustes, Seguranca. `-tela bloqueio`: Ajustes, Seguranca, Bloquear o app.
            .fullScreenCover(isPresented: $securityPage) {
                NavigationStack { DebugDemo.screen == "bloqueio" ? AnyView(AutoLockView()) : AnyView(SecuritySettingsView()) }
            }
            // `-tela passphrase-repita`: o campo de repetir a passphrase aparecendo.
            .fullScreenCover(item: $passphraseEntry) { wallet in NavigationStack { PassphraseEntryView(base: wallet) { _ in passphraseEntry = nil } } }
            .fullScreenCover(item: $usageWallet) { wallet in
                NavigationStack { PassphraseUsageView(wallet: wallet, previous: nil, onUse: { usageWallet = nil }, onRetry: { usageWallet = nil }) }
            }
            // `-tela remover`: a tela de remover a carteira, sem remover nada.
            .fullScreenCover(item: $removing) { wallet in RemoveWalletScreen(wallet: wallet) { _ in removing = nil } }
            // `-tela qr`: o leitor de QR (no simulador, a tela de sem camera).
            .fullScreenCover(isPresented: $qrScanner) { QRScannerSheet { _ in qrScanner = false } }
            .fullScreenCover(isPresented: $renewBatch) {
                RenewAllFlow(start: .resume(oldOrderIDs: []), demo: DemoContractReading.renewBatchScreen) { renewBatch = false }
            }
            // `-tela politica`: as tres opcoes de "Quando o Face ID mudar", com a espera escolhida.
            .fullScreenCover(isPresented: $facePolicies) {
                ScrollView { HardenedFaceChangeOptions(choice: .wait) { _ in }.padding(Space.gutter) }
                    .background(Palette.void.ignoresSafeArea())
            }
            .fullScreenCover(isPresented: $lockStory) {
                HardenedLockFlow(on: false, wallets: session.metadata.wallets) { _ in lockStory = false }
            }
            // `-tela passphrase-como` (com `-pagina N`, de 0 a 3): o "Como funciona" da passphrase.
            .fullScreenCover(isPresented: $passphraseSteps) { PassphraseHowItWorks(startPage: DebugDemo.page) }
            // `-tela andamento`: o anel de uma troca pela CoW em 45%, e o anel das
            // ordens abertas nos estados de ponta.
            .fullScreenCover(isPresented: $progress) { DemoOrderProgress() }
            // `-tela revisao`: a revisao de uma ordem limite de exemplo, sem rede.
            .fullScreenCover(isPresented: $reviewPreview) { DemoReviewPreview() }
            // `-tela leitura-contrato`: o cartao da leitura do contrato num estado fixo, sem rede.
            .fullScreenCover(isPresented: $contractReading) { DemoContractReading() }
            // A revisao da troca com a leitura do token comprado, e a do envio com o destino que e contrato, sem rede.
            .fullScreenCover(isPresented: $tradeReading) { DemoTradeReading() }
            .fullScreenCover(isPresented: $sendReading) { DemoSendReading() }
            .fullScreenCover(isPresented: $addReading) {
                NavigationStack {
                    // `-moeda-notas`: o PYUSD na Solana (Token-2022, lido na rede), cuja previa traz as notas neutras do emissor.
                    AddCustomTokenView(preset: DebugDemo.arguments.contains("-moeda-notas")
                        ? AddCustomTokenView.Preset(chain: Chain.find("solana"), kind: .token(contract: "2b1kV6DkPAnxd5ixfnxCpjxmKwqjjaYmCZfHsFu24GXo"))
                        : AddCustomTokenView.Preset(chain: Chain.find("base"),
                                                    kind: .token(contract: "0x532f27101965dd16442e59d40670faf5ebb142e4"))) { addReading = false }
                }
                .presentationBackground(Palette.void)
            }
            // `-tela animacao`: a animacao da troca e a do cancelamento.
            .fullScreenCover(isPresented: $animationPreview) {
                VStack(spacing: Space.xl) {
                    Spacer()
                    SwapProcessingIndicator(sell: .native(.base), buy: TokenRegistry.tokens.first { $0.chainID == "base" && $0.symbol == "USDC" })
                    Text("Enviando a troca").typeStyle(.title).foregroundStyle(Palette.ink)
                    SwapProcessingIndicator(sell: .native(.base), buy: TokenRegistry.tokens.first { $0.chainID == "base" && $0.symbol == "USDC" },
                                            cancelling: true)
                    Text("Enviando o cancelamento").typeStyle(.title).foregroundStyle(Palette.ink)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .background(Palette.void.ignoresSafeArea())
            }
            // `-tela carregando` e `-tela enviando`: a ordem limite de 1 ETH por USDC na
            // Base, parada na etapa de montar ou de enviar. `-tela enviando-ethereum`: a mesma na
            // Ethereum, com a nota da autorizacao antes.
            .fullScreenCover(isPresented: Binding(get: { tradeStage != nil }, set: { if !$0 { tradeStage = nil } })) {
                let chain: Chain = ["enviando-ethereum", "enviando-confirmacao"].contains(DebugDemo.screen ?? "") ? .ethereum : .base
                if let tradeStage, let wallet = session.selectedWallet, let account = wallet.account(chain),
                   let usdc = TokenRegistry.tokens.first(where: { $0.chainID == chain.id && $0.symbol == "USDC" }) {
                    let request = LimitOrderRequest(walletID: wallet.id, chain: chain, account: account, sell: .native(chain), buy: usdc,
                                                    amountIn: BigUInt.power(of: 10, 18), minimumOut: BigUInt(2_600) * BigUInt.power(of: 10, 6),
                                                    validFor: 604_800)
                    TradeReviewFlow(item: .init(kind: .limit(request), chain: chain, fiat: nil), onClose: { _ in self.tradeStage = nil },
                                    debugStage: tradeStage)
                }
            }
            .fullScreenCover(item: $editReview) { demo in
                TradeReviewFlow(item: demo.item, onClose: { _ in editReview = nil }, debugReview: demo.review)
            }
            .fullScreenCover(item: $sealing) { wallet in SealEnvelopeFlow(wallet: wallet) { sealing = nil } }
            .fullScreenCover(isPresented: $contracts) { NavigationStack { InstalledContractsView() } }
            .fullScreenCover(item: $contractRemoval) { RemoveDelegationSheet(target: $0) { _ in } }
            .fullScreenCover(isPresented: $widgetPreview) { WidgetPreviewScreen() }
            .fullScreenCover(isPresented: $opening) { OpenEnvelopeFlow(initialURL: DebugDemo.envelopeURL) { opening = false } }
            .fullScreenCover(item: $newWallet) { screen in
                switch screen {
                case .criar: NewWalletFlow(isFirstWallet: false) { newWallet = nil }
                case .seguranca: NavigationStack { ResponsibilityView(continueTitle: "Digitar as palavras") {} }
                case .observar: NavigationStack { WatchAddressView { newWallet = nil } }
                case .adicionar: AddWalletView(isFirst: false) { newWallet = nil }
                case .promessa: WelcomeTour { newWallet = nil }
                // Uma frase sorteada na hora e descartada: so para ver a placa.
                case .palavras:
                    if let draft = try? PhraseDraft(wordCount: 12) {
                        RecordWordsView(draft: draft, walletName: nil) { newWallet = nil }
                    }
                case .criada:
                    if let wallet = session.metadata.wallets.first {
                        WalletCreatedView(wallet: wallet, isFirst: false) { newWallet = nil }
                    }
                case .checagem: NavigationStack { DeviceCheckView {} }
                // `-tela aviso`: a folha do aviso de recebimento saiu (17/10/2026); abre os ajustes dele.
                case .aviso: NavigationStack { ReceiptWatchView() }
                // `-tela transacao` com `-transacao recebida|enviada|troca`: o detalhe de
                // uma transacao inventada, sem rede.
                case .transacao: NavigationStack { ActivityDetailView(entry: DemoNewWallet.sampleEntry) }
                // `-tela camera`: o leitor de QR; com `-camera-negada`, a tela de permissao.
                case .camera: QRScannerSheet { _ in newWallet = nil }
                case .frase: NavigationStack { ImportPhraseView { newWallet = nil } }
                case .selo: VStack(spacing: Space.lg) {
                        Spacer()
                        CoinFlipBadge(asset: .native(.base))
                        Text("Ordem limite criada").typeStyle(.title).foregroundStyle(Palette.ink)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity).background(Palette.void.ignoresSafeArea())
                }
            }
            .task(id: session.metadata.wallets.first?.id) {
                guard !shown, let first = session.metadata.wallets.first else { return }
                shown = true
                await DebugDemo.settle()
                if ["lacrar", "lacrar-parado", "lacrando", "senha-fraca"].contains(DebugDemo.screen) { sealing = first }
                if ["abrir", "envelope-como"].contains(DebugDemo.screen) { opening = true }
                if DebugDemo.screen == "voz" { voice = true }
                if DebugDemo.screen == "alertas" { alerts = true }
                if DebugDemo.screen == "reforcado" { hardened = true }
                if DebugDemo.screen == "politica" { facePolicies = true }
                if DebugDemo.screen == "qr" { qrScanner = true }
                if DebugDemo.screen == "renovar-lote" { renewBatch = true }
                if DebugDemo.screen == "remover" { removing = first }
                if DebugDemo.screen == "passphrase-repita" { passphraseEntry = first }
                if DebugDemo.screen == "passphrase-uso" { usageWallet = try? Self.throwawayWallet() }
                if DebugDemo.screen == "passphrase-uso-demo" { usageWallet = first }
                if ["seguranca", "bloqueio"].contains(DebugDemo.screen) { securityPage = true }
                if DebugDemo.screen == "bloquear" { lockStory = true }
                if DebugDemo.screen == "passphrase-como" { passphraseSteps = true }
                if ["suporte", "sobre"].contains(DebugDemo.screen) { support = true }
                if DebugDemo.screen == "andamento" { progress = true }
                if DebugDemo.screen == "revisao" { reviewPreview = true }
                if DebugDemo.screen == "animacao" { animationPreview = true }
                if DebugDemo.screen == "widgets" { widgetPreview = true }
                if DebugDemo.screen == "leitura-contrato" { contractReading = true }
                if DebugDemo.screen == "revisao-troca-leitura" { tradeReading = true }
                if DebugDemo.screen == "revisao-envio-contrato" { sendReading = true }
                if DebugDemo.screen == "adicionar-leitura" { addReading = true }
                if DebugDemo.screen == "carregando" { tradeStage = .planning }
                if ["enviando", "enviando-ethereum", "enviando-confirmacao"].contains(DebugDemo.screen) { tradeStage = .sending }
                if DebugDemo.screen == "ordem-criada" { tradeStage = .done }
                if ["edicao-fria", "etapa2-conferindo"].contains(DebugDemo.screen), let wallet = session.selectedWallet {
                    editReview = DemoEditReview.make(wallet: wallet, stepTwo: DebugDemo.screen == "etapa2-conferindo")
                }
                if ["contratos", "contratos-vazio"].contains(DebugDemo.screen) { contracts = true }
                if DebugDemo.screen == "contratos-remover", let account = first.account(.base) {
                    contractRemoval = RemoveDelegationTarget(walletID: first.id, chain: .base, account: account)
                }
                newWallet = DebugDemo.screen.flatMap(DemoNewWallet.init(rawValue:))
            }
    }
}

/// `-tela contratos-espera` e `-tela contratos-aba`: Contratos instalados na carteira empilhada na aba Ajustes, com a barra de
/// abas e o rodape de verdade, um instante depois de a aba abrir (14/12/2026). So as leituras sao as de mentira (`DemoContracts`).
struct DemoSettingsPush: ViewModifier {
    @State private var contracts = false

    func body(content: Content) -> some View {
        content
            .navigationDestination(isPresented: $contracts) { InstalledContractsView() }
            .task {
                guard DebugDemo.enabled, ["contratos-espera", "contratos-aba", "contratos-conferindo"].contains(DebugDemo.screen), !contracts else { return }
                await DebugDemo.settle()
                contracts = true
            }
            .modifier(DemoObservedPush())
    }
}

/// `-tela observada`: os ajustes de uma carteira so de observacao com tres enderecos (o mesmo endereco EVM na Ethereum, na
/// Base e na BNB Chain). `-tela observada-vazia`: a "Observada" das carteiras de exemplo, sem endereco nenhum, como o dono a
/// viu (17/12/2026). So na memoria, como as carteiras de exemplo.
enum DemoObserved {
    static var name: String { DebugDemo.screen == "observada-vazia" ? "Observada" : "Pedro" }

    @MainActor
    static func prepare(_ session: AppSession) {
        guard !session.metadata.wallets.contains(where: { $0.name == name }) else { return }
        let chains: [Chain] = DebugDemo.screen == "observada-vazia" ? [] : [.ethereum, .base, .bnb]
        let accounts = chains.map {
            DerivedAccount(chainID: $0.id, path: DerivationPath(components: []), address: "0x8Ba1f109551bD432803012645Ac136ddd64DBA72",
                           publicKey: [], accountXPub: nil)
        }
        session.metadata.wallets.append(WalletMeta(id: UUID(), name: name, kind: .watch(chainID: chains.first?.id ?? "bitcoin"),
                                                   origin: .watch, createdAt: .now, accounts: accounts, fingerprint: nil,
                                                   hasPassphrase: false, backupConfirmedAt: nil))
    }
}

/// Empilha os ajustes da carteira de `DemoObserved` na aba Ajustes, um instante depois de a aba abrir.
struct DemoObservedPush: ViewModifier {
    @Environment(AppSession.self) private var session
    @State private var wallet: UUID?

    func body(content: Content) -> some View {
        content
            .navigationDestination(item: $wallet) { WalletSettingsView(walletID: $0) }
            .task {
                guard DebugDemo.enabled, ["observada", "observada-vazia"].contains(DebugDemo.screen), wallet == nil else { return }
                await DebugDemo.settle()
                wallet = session.metadata.wallets.first { $0.name == DemoObserved.name }?.id
            }
    }
}

/// `-tela contratos`, `-tela contratos-vazio` e `-tela contratos-remover`: a tela de Contratos instalados na carteira e a
/// remocao com leituras de mentira, sem ir a rede. Em `contratos`, a Base tem um contrato instalado, a Avalanche nao
/// responde e as outras estao limpas; em `contratos-vazio`, todas limpas. Na remocao, a revisao tem linhas de exemplo e o
/// deslizar nao assina nada (nao ha plano).
enum DemoContracts {
    static var active: Bool { DebugDemo.screen?.hasPrefix("contratos") == true }
    /// `-tela contratos-espera`: a tela parada antes de conferir (a conferencia nao comeca sozinha).
    static var idle: Bool { DebugDemo.screen == "contratos-espera" }
    static let delegate = "0x63c0c19a282a1B52b07dD5a65b58948A07DAE32B"

    /// A leitura de mentira de uma rede, depois de uma espera (para o andamento aparecer); nil fora da demonstracao.
    static func read(_ chain: Chain) async -> EVMDelegationRevokeEngine.Reading? {
        guard active else { return nil }
        let index = Chain.all.firstIndex { $0.id == chain.id } ?? 0
        // `-tela contratos-conferindo`: as tres primeiras redes respondem, as outras nunca (a tela fica no andamento).
        if DebugDemo.screen == "contratos-conferindo", (Chain.all.filter { $0.family == .evm }.firstIndex { $0.id == chain.id } ?? 0) >= 3 {
            try? await Task.sleep(for: .seconds(3600))
        }
        try? await Task.sleep(for: .milliseconds(650 + 230 * (index % 4)))
        if DebugDemo.screen == "contratos-vazio" { return .clean }
        switch chain.id {
        case "base": return (try? EVMAddress(delegate)).map { .delegated($0) } ?? .clean
        case "avalanche": return .unknown
        default: return .clean
        }
    }

    /// A revisao de exemplo, com as linhas na ordem do plano de verdade (`EVMPlanner.planDelegationRevoke`).
    static func review(_ target: RemoveDelegationTarget) -> PlanReview? {
        guard active else { return nil }
        let chain = target.chain
        let contract = (try? EVMAddress(delegate))?.checksummed ?? delegate
        let account = (try? EVMAddress(target.account.address))?.checksummed ?? target.account.address
        return PlanReview(kind: .removeDelegation, title: EVMDelegationRevokeText.title, lines: [
            .init(kitText("Rede"), chain.name),
            .init(kitText("Conta"), account, verbatim: true),
            .init(kitText("Contrato instalado"), contract, verbatim: true),
            .init(kitText("O que esta transação faz"), kitText("Tira o contrato da conta nesta rede. Não move saldo.")),
            .init(kitText("Taxa estimada"), "0,0000041\u{00A0}\(chain.nativeSymbol)"),
            .init(kitText("Taxa máxima"), "0,0000093\u{00A0}\(chain.nativeSymbol)"),
            .init(kitText("Nonce"), "12"),
        ])
    }
}

/// `-tela ordens-gemea`: tres ordens abertas de exemplo na Base, sem ler a rede, para a folha da ordem e o "Criar tambem na
/// 1inch" / "Criar tambem na CoW" (pedido do dono, 14/12/2026): uma so na CoW (250 USDC por WETH), uma so na 1inch (100 USDC
/// por WETH) e um par nas duas (40 USDC por WETH). A lista mostra estas no lugar da leitura (`OpenOrdersSection.reload`), a
/// CoW "negocia" o par da ordem so da 1inch, e a revisao da gemea da ordem so da CoW sai do planejador de verdade
/// (`DualLimitPlanner.planSolo`), com um estado de rede de exemplo. Nada disto assina nem envia: o motor nao tem este plano.
enum DemoOpenOrders {
    static var active: Bool { DebugDemo.enabled && ["ordens-gemea", "limite-livre", "ordens-em-troca"].contains(DebugDemo.screen) }
    /// `-tela ordens-em-troca` (15/12/2026): a folha da ordem so da CoW aberta sozinha, marcada como nas maos do lote aberto
    /// (`LimitRenewalCenter.batchHandled`, so na memoria). Com `-livre`, a mesma folha sem a marca, para comparar.
    static var openSheetID: String? { DebugDemo.enabled && DebugDemo.screen == "ordens-em-troca" ? cowOnlyID : nil }
    static var marksRenewal: Bool { !DebugDemo.arguments.contains("-livre") }
    /// `-tela limite-livre-lendo`: a leitura das ordens abertas fica "em curso" para sempre, sem ir a rede, para a captura do
    /// livre antes da primeira leitura (14/12/2026).
    static var holdsReading: Bool { DebugDemo.enabled && DebugDemo.screen == "limite-livre-lendo" }

    /// O prazo das tres, fixo na sessao: a lista rele a cada 6 segundos, e as linhas nao mudam.
    static let validTo = UInt32(Date().addingTimeInterval(5 * 86_400).timeIntervalSince1970.rounded(.down))
    static let now = Date()

    static var usdc: Asset? { TokenRegistry.tokens.first { $0.chainID == "base" && $0.symbol == "USDC" } }
    static var weth: Asset? { TokenRegistry.tokens.first { $0.chainID == "base" && $0.symbol == "WETH" } }

    /// Um UID da CoW deste dono: 32 bytes de exemplo, o endereco e o `validTo` (o que o motor confere da gemea).
    static func uid(_ fill: UInt8) -> String {
        let owner = (try? EVMAddress(DebugDemo.evmAddress))?.bytes ?? []
        return Hex.encode([UInt8](repeating: fill, count: 32) + owner + withUnsafeBytes(of: validTo.bigEndian, Array.init), prefix: true)
    }

    static let cowOnlyID = uid(0x11)
    static let oneInchOnlyID = Hex.encode([UInt8](repeating: 0x22, count: 32), prefix: true)
    static let pairCoWID = uid(0x33)
    static let pairOneInchID = Hex.encode([UInt8](repeating: 0x44, count: 32), prefix: true)

    /// As ordens de exemplo, so na carteira de teste; nil fora da demonstracao (a lista le a rede como sempre).
    static func orders(_ wallet: WalletMeta) -> [OpenOrder]? {
        guard active, DebugDemo.isDemoWallet(wallet), let usdc, let weth else { return nil }
        let expires = Date(timeIntervalSince1970: TimeInterval(validTo))
        func make(_ id: String, _ venue: LimitOrderVenue, usdcAmount: UInt64, weth minimum: String, hoursAgo: Double,
                  sibling: String? = nil) -> OpenOrder {
            let sell = BigUInt(usdcAmount) * BigUInt.power(of: 10, 6)
            var order = OpenOrder(id: id, chain: .base, sellAssetID: usdc.id, buyAssetID: weth.id, remainingSell: sell,
                                  minimumBuy: BigUInt(decimal: minimum) ?? 1, expiresAt: expires, sources: venue == .cow ? 2 : 1,
                                  cancellations: venue == .cow ? [.offchain, .onchain] : [.onchain], totalSell: sell, receivedBuy: 0,
                                  createdAt: now.addingTimeInterval(-hoursAgo * 3_600), venue: venue, siblingID: sibling)
            if sibling != nil { order.twin = .bothOpen }
            return order
        }
        return [
            make(cowOnlyID, .cow, usdcAmount: 250, weth: "80000000000000000", hoursAgo: 1),
            make(oneInchOnlyID, .oneInch, usdcAmount: 100, weth: "32000000000000000", hoursAgo: 2),
            make(pairCoWID, .cow, usdcAmount: 40, weth: "12800000000000000", hoursAgo: 3, sibling: pairOneInchID),
            make(pairOneInchID, .oneInch, usdcAmount: 40, weth: "12800000000000000", hoursAgo: 3, sibling: pairCoWID),
        ]
    }

    /// O que a CoW diz do par da ordem so da 1inch: negocia (sem ir a rede).
    static func cowSupport(_ order: OpenOrder) -> LimitOrderPairSupport? {
        active && order.id == oneInchOnlyID ? .open : nil
    }

    /// A revisao da gemea na 1inch da ordem de exemplo so da CoW, pelo planejador de verdade (o mesmo do motor), com um estado
    /// de rede de exemplo. nil fora da demonstracao e para qualquer outro pedido.
    static func twinPlan(_ request: LimitOrderRequest) -> SigningPlan? {
        guard active, case .cow(let id) = request.twinOf, id == cowOnlyID, request.venue == .oneInch, let uid = Hex.decode(id),
              let account = try? EVMAccount(path: request.account.path, publicKey: request.account.publicKey),
              let sell = token(request.sell, chain: request.chain), let buy = token(request.buy, chain: request.chain),
              var intent = try? CoWLimitOrderIntent(owner: account.address, sell: .token(sell), buy: .token(buy), sellAmount: request.amountIn,
                                                    buyAmount: request.minimumOut, validFor: CoWProtocol.untilCancelledValidity),
              let whitelisted = try? EVMAddress("0x9c4dffb4f7e8217a8ac0555d67e125f8769284ba"),
              let fee = try? OneInchFeeTerms(feeBps: 30, whitelistDiscountPercent: 0, whitelist: [whitelisted])
        else { return nil }
        intent.exactValidTo = CoWProtocol.validTo(ofUID: uid)
        let network = EVMNetworkState(chain: request.chain, pendingNonces: [3, 3], baseFeePerGas: BigUInt(5_000_000),
                                      priorityFees: EVMPriorityFees(slow: 1_000_000, normal: 1_000_000, fast: 1_000_000),
                                      gasEstimate: 46_000, l1DataFee: BigUInt(1_000_000_000), nativeBalance: BigUInt.power(of: 10, 17),
                                      destinationHasCode: true)
        let state = OneInchChainState(network: network, allowance: 0, slot: 7, slotWord: 0, openSellTotal: 0, fee: fee)
        return try? DualLimitPlanner.planSolo(walletID: request.walletID, account: account, intent: intent, state: state,
                                              sellTokenState: EVMTokenState(contractHasCode: true, balance: request.amountIn * BigUInt(4)),
                                              twinOfCoW: uid).signingPlan
    }

    private static func token(_ asset: Asset, chain: Chain) -> EVMToken? {
        guard case .token(let contract) = asset.kind, let address = try? EVMAddress(contract) else { return nil }
        return EVMToken(chain: chain, contract: address, symbol: asset.symbol, decimals: UInt8(asset.decimals))
    }
}

/// Auditoria 6 de 18/12/2026: a revisao da edicao de uma ordem limite de exemplo (250 USDC por WETH na Base, so na CoW), com
/// o plano montado pelo planejador de verdade e um estado de rede de exemplo, sem rede e sem assinar nada:
/// - `-tela edicao-fria -fria -fria-escolhida`: a etapa 1 (o cancelamento da antiga) com a Escalibur Cold, e o aviso de que a
///   troca fica so nesta sessao do app (L2);
/// - `-tela etapa2-conferindo`: a etapa 2 (a ordem nova) com a conferencia das tentativas anteriores rodando (I3).
struct DemoEditReview: Identifiable {
    let id = UUID()
    let item: TradeReviewFlow.Item
    let review: TradeReviewFlow.DebugReview

    static func make(wallet: WalletMeta, stepTwo: Bool) -> DemoEditReview? {
        guard let usdcAsset = DemoOpenOrders.usdc, let wethAsset = DemoOpenOrders.weth, let derived = wallet.account(.base),
              let account = try? EVMAccount(path: derived.path, publicKey: derived.publicKey),
              case .token(let usdcContract) = usdcAsset.kind, case .token(let wethContract) = wethAsset.kind,
              let usdcAddress = try? EVMAddress(usdcContract), let wethAddress = try? EVMAddress(wethContract) else { return nil }
        let sold = BigUInt(250) * BigUInt.power(of: 10, 6)
        let minimum = BigUInt(80_000_000_000_000_000)
        // A antiga: um UID da CoW deste dono.
        let validTo = UInt32(Date().addingTimeInterval(5 * 86_400).timeIntervalSince1970.rounded(.down))
        let uid = [UInt8](repeating: 0x5a, count: 32) + account.address.bytes + withUnsafeBytes(of: validTo.bigEndian, Array.init)
        let oldID = Hex.encode(uid, prefix: true)
        let old = OpenOrder(id: oldID, chain: .base, sellAssetID: usdcAsset.id, buyAssetID: wethAsset.id, remainingSell: sold,
                            minimumBuy: minimum, expiresAt: Date(timeIntervalSince1970: TimeInterval(validTo)), sources: 2,
                            cancellations: [.offchain, .onchain], totalSell: sold, receivedBuy: 0, createdAt: Date().addingTimeInterval(-3_600),
                            venue: .cow)
        // A nova: o minimo um pouco acima.
        let newMinimum = BigUInt(84_000_000_000_000_000)
        let request = LimitOrderRequest(walletID: wallet.id, chain: .base, account: derived, sell: usdcAsset, buy: wethAsset,
                                        amountIn: sold, minimumOut: newMinimum, validFor: 7 * 86_400)
        var item = TradeReviewFlow.Item(kind: .limit(request), chain: .base, fiat: nil)
        item.cancelFirst = TradeReviewFlow.Replacement(order: old, via: .offchain)
        let plan: SigningPlan?
        if stepTwo {
            let usdc = EVMToken(chain: .base, contract: usdcAddress, symbol: "USDC", decimals: 6)
            let weth = EVMToken(chain: .base, contract: wethAddress, symbol: "WETH", decimals: 18)
            let network = EVMNetworkState(chain: .base, pendingNonces: [3, 3], baseFeePerGas: BigUInt(5_000_000),
                                          priorityFees: EVMPriorityFees(slow: 1_000_000, normal: 1_000_000, fast: 1_000_000),
                                          gasEstimate: 46_000, l1DataFee: BigUInt(1_000_000_000), nativeBalance: BigUInt.power(of: 10, 17),
                                          destinationHasCode: true)
            let state = CoWChainState(network: network, sellToken: EVMTokenState(contractHasCode: true, balance: sold * 4, allowance: sold * 4))
            plan = (try? CoWLimitOrderIntent(owner: account.address, sell: .token(usdc), buy: .token(weth), sellAmount: sold,
                                             buyAmount: newMinimum, validFor: 7 * 86_400))
                .flatMap { try? CoWPlanner.planLimitOrder(walletID: wallet.id, account: account, intent: $0, state: state).signingPlan }
        } else {
            plan = try? CoWPlanner.planOffchainCancellation(walletID: wallet.id, account: account, chain: .base, uids: [uid])
        }
        guard let plan else { return nil }
        return DemoEditReview(item: item, review: TradeReviewFlow.DebugReview(plan: plan, cancelled: stepTwo, checking: stepTwo))
    }
}

/// As telas de carteira nova que `-tela` abre direto.
enum DemoNewWallet: String, Identifiable {
    case adicionar, criar, seguranca, observar, promessa, checagem, frase, selo, criada, palavras, transacao, camera, aviso
    var id: String { rawValue }

    static var sampleEntry: ActivityEntry {
        let arguments = ProcessInfo.processInfo.arguments
        let variant = arguments.firstIndex(of: "-transacao").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil } ?? "recebida"
        let token = { (chain: String, symbol: String) in TokenRegistry.tokens.first { $0.chainID == chain && $0.symbol == symbol } }
        let date = Date().addingTimeInterval(-5_400)
        switch variant {
        case "enviada":
            return ActivityEntry(id: "demo-enviada", chainID: "arbitrum", direction: .sent, asset: .native(.arbitrum),
                                 amount: BigUInt(125) * BigUInt.power(of: 10, 15), counterparty: "0x8ba1f109551bD432803012645Ac136ddd64DBA72",
                                 date: date, status: .pending(nil), fee: BigUInt(21) * BigUInt.power(of: 10, 12),
                                 hash: "0x5c504ed432cb51138bcf09aa5e8a410dd4a1e204ef84bfed1be16dfba1b22060", suspicious: false)
        case "troca":
            return ActivityEntry(id: "demo-troca", chainID: "base", direction: .swap, asset: .native(.base),
                                 amount: BigUInt.power(of: 10, 18) / 2, counterparty: nil, date: date, status: .confirmed,
                                 fee: BigUInt(9) * BigUInt.power(of: 10, 12),
                                 hash: "0x9fc76417374aa880d4449a1f7f31ec597f00b1f6f3dd2d66f4c9c6c445836d8b", suspicious: false,
                                 receivedAsset: token("base", "USDC"), receivedAmount: BigUInt(1_302_450_000))
        default:
            return ActivityEntry(id: "demo-recebida", chainID: "solana", direction: .received, asset: token("solana", "USDC"),
                                 amount: BigUInt(250_000_000), counterparty: "7v91N7iZ9mNicL8WfG6cgSCKyRXydQjLh6UYBWwm6y1Q",
                                 date: date, status: .confirmed, fee: nil,
                                 hash: "5VERv8NMvzbJMEkV8xnrLkEaWRtSz9CosKDYjCJjBRnbJLgp8uirBgmQpjKhoR4tjF3ZpRzrFmBV6UjKdiSZkQUW", suspicious: false)
        }
    }
}
/// O andamento de uma ordem sem rede, para conferir o desenho.
struct DemoOrderProgress: View {
    @Environment(AppSession.self) private var session

    var body: some View {
        let usdc = TokenRegistry.tokens.first { $0.chainID == "ethereum" && $0.symbol == "USDC" }
        let progress = OrderProgress(
            id: "0x00", state: .open, totalSell: BigUInt(8_000) * BigUInt.power(of: 10, 18),
            soldSell: BigUInt(3_600) * BigUInt.power(of: 10, 18), receivedBuy: BigUInt(8_971_000) * BigUInt.power(of: 10, 6),
            minimumBuy: BigUInt(19_927_226) * BigUInt.power(of: 10, 6), expiresAt: Date().addingTimeInterval(2_400)
        )
        VStack(spacing: 0) {
            Spacer()
            if let account = session.selectedWallet?.account(.ethereum) {
                OrderProgressPanel(kind: .swap, chain: .ethereum, orderID: "0x00", account: account, sell: .native(.ethereum), buy: usdc,
                                   preview: progress)
            }
            Spacer()
            HStack(spacing: Space.lg) {
                ForEach([0, 0.004, 0.45, 1], id: \.self) { fraction in FillRing(fraction: fraction, size: 44) }
            }
            .padding(.bottom, Space.xl)
        }
        .padding(.horizontal, Space.gutter)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.void.ignoresSafeArea())
    }
}
/// A revisao de uma ordem limite de exemplo: as moedas com a seta, o titulo, o cartao
/// dos enderecos fechado e o botao curto.
/// O cartao "Leitura do contrato" num estado fixo (`-estado`), montado pelo Kit com achados
/// de exemplo, para conferir o desenho sem ler a rede nem mexer em carteira. `-estado grade` mostra
/// os estados um embaixo do outro. Pedido do dono, 14/12/2026: `nada`, token da lista com nada encontrado (o check
/// verde, o caso real); `verde`, nada encontrado com a venda testada que passou (verde, montado a mao); `nada-neutro`,
/// fora da lista sem a venda testada (o cartao neutro, so montado a mao); `nada-compra-maior`, a venda testada com a
/// compra maior que o testado (neutro, com a linha no painel); `incompleto`, Atencao so com a venda nao testada (a frase
/// de leitura incompleta).
struct DemoContractReading: View {
    @State private var confirming = false
    static let asset = Asset(chainID: "base", kind: .token(contract: "0x64da67a12a46f1ddf337393e2da12ed0a507ad3d"), symbol: "DEMO",
                             name: "Demo", decimals: 18, coingeckoID: nil, isStablecoin: false, origin: .discovered)
    static let someone = try! EVMAddress("0x8a3f6c0e9b5d4f2a1c7e0b9d8f6a5c4e3b2d1f0a")
    static let states = ["lendo", "vermelho", "ambar", "nao-testado", "pouca-liquidez", "pouca-liquidez-so", "nada", "verde", "nada-neutro",
                         "nada-compra-maior", "incompleto", "erro", "lista", "adicionar-vermelho"]

    static func argument(_ name: String) -> String? {
        let arguments = DebugDemo.arguments
        guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    static var state: String { argument("-estado") ?? "vermelho" }

    /// Os estados de exemplo do "Renovar todas" em lote (`-tela renovar-lote -estado ...`), refeitos em 16/12/2026 para a tela
    /// nova (todas as redes numa confirmacao): `carregando`, `cancelar`, `andamento`, `criar`, `enviando`, `resumo` e
    /// `resumo-falha`; do build 27, `cancelar-contrato`, `nada-cancelado`, `andamento-conta`, `confirmando-conta`,
    /// `criar-todas` (com `-ver-todas`) e `criar-falhou`; da auditoria 2 (17/12/2026), `limitando`. As moedas sao as da lista do
    /// app (as logos de verdade); valores, redes e textos como na tela real.
    static var renewBatchScreen: RenewAllScreen {
        func token(_ chain: Chain, _ symbol: String) -> Asset? { TokenRegistry.assets(on: chain).first { $0.symbol == symbol } }
        func units(_ value: UInt64, _ decimals: Int) -> BigUInt { BigUInt(value) * BigUInt.power(of: 10, decimals) }
        func order(_ id: String, _ chain: Chain, _ sell: String, _ sold: BigUInt, _ buy: String, _ minimum: BigUInt,
                   detail: String? = nil, notes: [String] = [], orders: Int = 1) -> RenewAllOrder {
            RenewAllOrder(id: id, chain: chain, sell: token(chain, sell), buy: token(chain, buy), amount: sold, minimum: minimum,
                          detail: detail, notes: notes, orders: orders)
        }
        let thirty = [String(localized: "CoW"), String(localized: "30 dias")].joined(separator: " · ")
        let both = [String(localized: "CoW e 1inch"), String(localized: "30 dias")].joined(separator: " · ")
        let baseRows = [
            order("b1", .base, "USDC", units(1_000, 6), "WETH", BigUInt(400_000_000_000_000_000), detail: thirty),
            order("b2", .base, "USDC", units(250, 6), "WETH", BigUInt(100_000_000_000_000_000), detail: both, orders: 2),
            order("b3", .base, "USDC", units(500, 6), "cbBTC", BigUInt(500_000),
                  detail: [String(localized: "CoW"), String(localized: "7 dias")].joined(separator: " · ")),
        ]
        let arbRows = [
            order("a1", .arbitrum, "USDC", units(300, 6), "WETH", BigUInt(120_000_000_000_000_000), detail: thirty),
            order("a2", .arbitrum, "USDC", units(120, 6), "ARB", units(300, 18), detail: thirty),
        ]
        let ethRows = [order("e1", .ethereum, "USDC", units(2_000, 6), "WETH", BigUInt(800_000_000_000_000_000), detail: thirty)]
        let coins = [token(.base, "USDC"), token(.base, "WETH"), token(.base, "cbBTC"), token(.arbitrum, "ARB")].compactMap { $0 }
        let total = (baseRows + arbRows + ethRows).reduce(0) { $0 + $1.orders }
        let fee = Fmt.crypto(BigUInt(40_000_000_000_000), decimals: 18, symbol: "ETH")
        switch argument("-estado") ?? "cancelar" {
        case "carregando":
            return .loading(RenewAllLoading(text: String(localized: "Montando o lote…"), coins: coins))
        case "andamento":
            return .progress(RenewAllProgress(phase: .cancelling, networks: [
                .init(id: "base", name: "Base", text: String(localized: "Cancelamentos enviados"), done: true),
                .init(id: "arbitrum", name: "Arbitrum", text: String(localized: "Esperando o bloco da rede"), done: false),
                .init(id: "ethereum", name: "Ethereum", text: String(localized: "Esperando a sua confirmação"), done: false),
            ], coins: coins, counts: RenewAllCounts(total: total, cancelled: 4, recreated: 0, left: 8), canClose: false))
        case "criar":
            let double = DualLimitPlanner.dualAcknowledgementText(double: Fmt.crypto(units(500, 6), decimals: 6, symbol: "USDC"))
            var below = arbRows[1]
            below.notes = [String(localized: "Abaixo do preço de agora")]
            // A autorizacao que o plano assina, como a revisao de uma ordem so mostra (auditoria de 16/12/2026). Na primeira
            // ordem do token, o total das duas da CoW vendendo USDC (300 + 120): o texto do total (build 27, 17/12/2026).
            // M2 (auditoria de 17/12/2026): no cartao da rede, fora da lista.
            let approving = [RenewBatchDriver.approvalTotalText(amount: Fmt.crypto(units(420, 6), decimals: 6, symbol: "USDC", style: .full),
                                                                symbol: "USDC"),
                             String(localized: "Autorizado a gastar") + ": " + String(localized: "CoW") + " · " + CoWProtocol.vaultRelayer.checksummed]
            let arbFee = Fmt.crypto(BigUInt(20_000_000_000_000), decimals: 18, symbol: "ETH")
            return .createReview(RenewAllCreateReview(
                networks: [.init(id: "base", name: "Base", orders: baseRows),
                           .init(id: "arbitrum", name: "Arbitrum", orders: [arbRows[0], below], transactions: 1, fee: arbFee, approvals: approving)],
                waiting: ethRows.map { var row = $0; row.detail = String(localized: "Entra assim que a rede confirmar o cancelamento."); return row },
                excluded: [],
                consentText: String(localized: "Criar mesmo abaixo do preço de agora: \(Fmt.crypto(units(120, 6), decimals: 6, symbol: "USDC"))."),
                doubleText: double, more: 0, newOrders: 6,
                counts: RenewAllCounts(total: total, cancelled: total, recreated: 0, left: 8)))
        case "enviando":
            return .progress(RenewAllProgress(phase: .confirming, networks: [
                .init(id: "base", name: "Base", text: String(localized: "Cancelamentos confirmados"), done: true),
                .init(id: "arbitrum", name: "Arbitrum", text: String(localized: "Cancelamentos confirmados"), done: true),
                .init(id: "ethereum", name: "Ethereum", text: RenewAllTexts.confirming(1), done: false),
            ], coins: coins, counts: RenewAllCounts(total: total, cancelled: total, recreated: 0, left: 8), canClose: true))
        // O andamento parado na CoW que nao recebeu o cancelamento: o pedido de confirmar ali mesmo (auditoria de 16/12/2026).
        case "cow-pendente":
            return .progress(RenewAllProgress(phase: .confirming, networks: [
                .init(id: "base", name: "Base", text: RenewAllTexts.cowPending(2), done: false),
                .init(id: "arbitrum", name: "Arbitrum", text: String(localized: "Cancelamentos confirmados"), done: true),
            ], coins: coins, counts: RenewAllCounts(total: total, cancelled: total - 2, recreated: 0, left: 8), canClose: true, cowPending: 2,
                                              cowOrders: Array(baseRows.prefix(2))))
        case "resumo":
            return .summary(RenewAllSummary(created: baseRows + arbRows + ethRows, notCreated: [], waiting: [], skipped: [],
                                            counts: RenewAllCounts(total: total, cancelled: total, recreated: total, left: 8), canRetry: false))
        case "resumo-falha":
            var failed = arbRows[1]
            failed.notes = [String(localized: "A CoW recusou: o saldo do token não cobre o valor da venda.")]
            return .summary(RenewAllSummary(created: baseRows + [arbRows[0]] + ethRows, notCreated: [failed], waiting: [], skipped: [],
                                            counts: RenewAllCounts(total: total, cancelled: total, recreated: total - 1, left: 8), canRetry: true))
        // Build 27 (17/12/2026), para as capturas: o token fora da lista com a leitura do contrato e a caixa do aceite (FIX 9a).
        case "cancelar-contrato":
            let risk = ContractRisk(findings: [.ownerPower(.burnOthers, signatures: []), .ownerPower(.mint, signatures: []), .owner(someone)],
                                    subject: .token(listed: false), sale: .unavailable(.noKnownPool))
            let rows = RenewAllTexts.rowsAndOrders(rows: 2, orders: 2)
            return .cancelReview(RenewAllCancelReview(
                networks: [.init(id: "base", name: "Base", cowCancels: 2, oneInchCancels: 1, oneInchFee: fee, cowCreates: 2, oneInchCreates: 0,
                                 bothCreates: 1, twins: 0, deadlines: [RenewAllDeadline(days: 7, count: 1), RenewAllDeadline(days: 30, count: 2)],
                                 orders: baseRows)],
                counts: RenewAllCounts(total: 4, cancelled: 0, recreated: 0, left: 8),
                contracts: [RenewAllContract(id: "base|demo", title: "DEMO · Base · \(rows)",
                                             card: ContractReading.card(risk, chain: .base, listed: false), accepted: false, unreadable: false)]))
        // Nenhuma rede enviou: o motivo no alto e o "Tentar de novo" (build 27).
        case "nada-cancelado":
            var review = RenewAllCancelReview(
                networks: [.init(id: "base", name: "Base", cowCancels: 3, oneInchCancels: 1, oneInchFee: fee, cowCreates: 2, oneInchCreates: 0,
                                 bothCreates: 1, twins: 0, deadlines: [RenewAllDeadline(days: 7, count: 1), RenewAllDeadline(days: 30, count: 2)],
                                 orders: baseRows),
                           .init(id: "arbitrum", name: "Arbitrum", cowCancels: 2, oneInchCancels: 0, oneInchFee: nil, cowCreates: 2, oneInchCreates: 0,
                                 bothCreates: 0, twins: 0, deadlines: [RenewAllDeadline(days: 30, count: 2)], orders: arbRows)],
                counts: RenewAllCounts(total: 6, cancelled: 0, recreated: 0, left: 8))
            review.retry = true
            review.topNote = [String(localized: "Nada foi cancelado. As ordens continuam como estavam."),
                              "Base: " + RenewAllTexts.expired, "Arbitrum: " + LimitReplacements.notSaved].joined(separator: "\n")
            return .cancelReview(review)
        // O andamento com a conta de todas as redes juntas (FIX 9c): cancelando e confirmando.
        case "andamento-conta":
            var progress = RenewAllProgress(phase: .cancelling, networks: [
                .init(id: "base", name: "Base", text: String(localized: "Cancelamentos enviados"), done: true),
                .init(id: "arbitrum", name: "Arbitrum", text: String(localized: "Esperando o bloco da rede"), done: false),
                .init(id: "ethereum", name: "Ethereum", text: String(localized: "Esperando a sua confirmação"), done: false),
            ], coins: coins, counts: RenewAllCounts(total: total, cancelled: 4, recreated: 0, left: 8), canClose: false)
            progress.line = RenewAllRunner.counter(String(localized: "Cancelando"), 4, of: total)
            return .progress(progress)
        case "confirmando-conta":
            var progress = RenewAllProgress(phase: .confirming, networks: [
                .init(id: "base", name: "Base", text: String(localized: "Cancelamentos confirmados"), done: true),
                .init(id: "arbitrum", name: "Arbitrum", text: String(localized: "Confirmando: \(1) de \(2)"), done: false),
                .init(id: "ethereum", name: "Ethereum", text: String(localized: "Confirmando: \(0) de \(1)"), done: false),
            ], coins: coins, counts: RenewAllCounts(total: total, cancelled: total, recreated: 0, left: 8), canClose: true)
            progress.line = RenewAllRunner.counter(String(localized: "Confirmando"), 5, of: total)
            return .progress(progress)
        // Auditoria 2 de 17/12/2026, item 2: o envio das novas com a 1inch limitando as chamadas numa rede (a linha calma
        // embaixo dela; as linhas seguem enviando) e a conta pelas respondidas.
        case "limitando":
            let reason = RenewWaitReason.oneInchRateLimited.text
            var progress = RenewAllProgress(phase: .creating, networks: [
                .init(id: "base", name: "Base", text: String(localized: "Criando: \(2) de \(3)"), done: false, note: reason),
                .init(id: "arbitrum", name: "Arbitrum", text: String(localized: "Criando: \(2) de \(2)"), done: true),
                .init(id: "ethereum", name: "Ethereum", text: String(localized: "Criando: \(1) de \(1)"), done: true),
            ], coins: coins, counts: RenewAllCounts(total: total, cancelled: total, recreated: 5, left: 8), canClose: false)
            progress.line = RenewAllRunner.counter(String(localized: "Criando"), 5, of: 6)
            return .progress(progress)
        // A criacao com uma rede de 8 linhas (com `-ver-todas`, todas abertas) e a linha do total da autorizacao (FIX 9b).
        case "criar-todas":
            let approving = [RenewBatchDriver.approvalTotalText(amount: Fmt.crypto(units(2_150, 6), decimals: 6, symbol: "USDC", style: .full),
                                                                symbol: "USDC"),
                             String(localized: "Autorizado a gastar") + ": " + String(localized: "CoW") + " · " + CoWProtocol.vaultRelayer.checksummed,
                             RenewBatchDriver.approvalTotalText(amount: Fmt.crypto(units(250, 6), decimals: 6, symbol: "USDC", style: .full),
                                                                symbol: "USDC"),
                             String(localized: "Autorizado a gastar") + ": " + String(localized: "1inch") + " · " + OneInchProtocol.router.checksummed]
            let more = (1...5).map { index in
                order("m\(index)", .base, "USDC", units(UInt64(40 * index), 6), "WETH", BigUInt(16_000_000_000_000_000) * BigUInt(index), detail: thirty)
            }
            let rows = baseRows + more
            return .createReview(RenewAllCreateReview(
                networks: [.init(id: "base", name: "Base", orders: rows, transactions: 2, fee: fee, approvals: approving)],
                more: 0, newOrders: rows.count,
                counts: RenewAllCounts(total: rows.reduce(0) { $0 + $1.orders }, cancelled: rows.reduce(0) { $0 + $1.orders }, recreated: 0, left: 8)))
        // A criacao com a rede que nao cancelou no alto (build 27): o motivo no titulo, nada dela foi cancelado.
        case "criar-falhou":
            let title = String(localized: "\("Ethereum"): não foi possível montar. \(LimitReplacements.notSaved) Nada desta rede é cancelado.")
            return .createReview(RenewAllCreateReview(
                networks: [.init(id: "base", name: "Base", orders: baseRows), .init(id: "arbitrum", name: "Arbitrum", orders: arbRows)],
                failed: [RenewAllGroup(id: "ethereum", title: title, orders: ethRows)],
                more: 0, newOrders: 5,
                counts: RenewAllCounts(total: total, cancelled: total - 1, recreated: 0, left: 8)))
        default:
            // "Ficam como estao", agrupadas pelo motivo; o grupo com mais de 5 mostra 5 e o "Ver todas".
            let pair = String(localized: "Esta ordem já está nos dois livros. Para renová-la, escolha Nas duas.")
            let unsupported = String(localized: "A CoW não negocia este par.")
            let many = (1...7).map { index in
                order("p\(index)", .base, "USDC", units(UInt64(50 * index), 6), "WETH", BigUInt(20_000_000_000_000_000) * BigUInt(index))
            }
            return .cancelReview(RenewAllCancelReview(
                networks: [
                    .init(id: "base", name: "Base", cowCancels: 3, oneInchCancels: 1, oneInchFee: fee, cowCreates: 2, oneInchCreates: 0,
                          bothCreates: 1, twins: 0, deadlines: [RenewAllDeadline(days: 7, count: 1), RenewAllDeadline(days: 30, count: 2)], orders: baseRows),
                    .init(id: "arbitrum", name: "Arbitrum", cowCancels: 2, oneInchCancels: 0, oneInchFee: nil, cowCreates: 2, oneInchCreates: 0,
                          bothCreates: 0, twins: 0, deadlines: [RenewAllDeadline(days: 30, count: 2)], orders: arbRows),
                    .init(id: "ethereum", name: "Ethereum", cowCancels: 1, oneInchCancels: 0, oneInchFee: nil, cowCreates: 1, oneInchCreates: 0,
                          bothCreates: 0, twins: 0, deadlines: [RenewAllDeadline(days: 30, count: 1)], orders: ethRows),
                ],
                skipped: [RenewAllGroup(id: "par", title: pair, orders: many),
                          RenewAllGroup(id: "par-cow", title: unsupported, orders: [order("u1", .base, "USDC", units(80, 6), "cbBTC", BigUInt(90_000))])],
                counts: RenewAllCounts(total: total, cancelled: 0, recreated: 0, left: 8)))
        }
    }

    /// `-leitura <estado>`: as telas de verdade (detalhe do token, adicionar moeda) mostram este cartao
    /// no lugar da leitura da rede.
    static var override: ContractReadingCard? { argument("-leitura").map(card(for:)) }

    static func sale(buy: Int, sell: Int, recognizable: Bool = true) -> EVMSaleTest {
        EVMSaleTest(buyTaxBps: buy, routerSellTaxBps: sell, block: 1, testedValue: BigUInt(12_500_000_000_000_000),
                    soldPerMillion: 990_000, secondsBetween: 300, recognizable: recognizable)
    }

    static var card: ContractReadingCard { card(for: state) }

    static func card(for state: String) -> ContractReadingCard {
        let base = Chain.find("base")
        switch state {
        case "lendo": return ContractReading.readingCard(worst: nil, listed: false)
        case "erro": return ContractReading.failedCard(worst: nil, listed: false)
        case "ambar", "ambar-compra":
            let sale = EVMSellOutcome.sold(Self.sale(buy: 0, sell: 250))
            let risk = ContractRisk(findings: [.transferTax(buyBps: 0, sellBps: 250, roundTripBps: 250), .simulationRecognizable,
                                               .ownerPower(.adjustableFee, signatures: []), .owner(someone)],
                                    subject: .token(listed: false), sale: sale)
            return ContractReading.card(risk, chain: base, listed: false,
                                        purchase: state == "ambar-compra" ? BigUInt(50_000_000_000_000_000) : nil)
        case "nao-testado":
            let risk = ContractRisk(findings: [.saleNotSimulated(.noKnownPool), .ownerPower(.mint, signatures: [])],
                                    subject: .token(listed: false), sale: .unavailable(.noKnownPool))
            return ContractReading.card(risk, chain: base, listed: false)
        case "pouca-liquidez", "pouca-liquidez-so":
            // A venda nao testada por pouca liquidez: o painel do teste fica escondido. `-so`: o unico achado.
            let findings: [ContractRisk.Finding] = state == "pouca-liquidez-so" ? [.saleNotSimulated(.lowLiquidity)]
                : [.saleNotSimulated(.lowLiquidity), .ownerPower(.mint, signatures: []), .owner(someone)]
            return ContractReading.card(ContractRisk(findings: findings, subject: .token(listed: false), sale: .unavailable(.lowLiquidity)),
                                        chain: base, listed: false)
        case "verde", "nada-compra-maior":
            // Montado a mao: nada encontrado e a venda testada que passou (`ContractReading.clears`). Com a compra maior que o
            // testado, neutro.
            let sale = EVMSellOutcome.sold(Self.sale(buy: 0, sell: 0, recognizable: false))
            return ContractReading.card(ContractRisk(findings: [], subject: .token(listed: false), sale: sale), chain: base, listed: false,
                                        purchase: state == "nada-compra-maior" ? BigUInt(50_000_000_000_000_000) : nil)
        case "nada-neutro":
            return ContractReading.card(ContractRisk(findings: [], subject: .token(listed: false)), chain: base, listed: false)
        case "incompleto":
            let risk = ContractRisk(findings: [.saleNotSimulated(.noKnownPool)], subject: .token(listed: false), sale: .unavailable(.noKnownPool))
            return ContractReading.card(risk, chain: base, listed: false)
        case "nada":
            return ContractReading.card(ContractRisk(findings: [], subject: .token(listed: true)), chain: base, listed: true)
        case "lista":
            let risk = ContractRisk(findings: [.ownerPower(.blocklist, signatures: []), .ownerPower(.freeze, signatures: []),
                                               .upgradeableProxy(kind: .eip1967, implementation: nil, admin: someone)],
                                    subject: .token(listed: true))
            return ContractReading.card(risk, chain: base, listed: true)
        default:
            let risk = ContractRisk(findings: [.sellReverted, .ownerPower(.blocklist, signatures: []), .ownerRenounced,
                                               .upgradeableProxy(kind: .eip1967, implementation: nil, admin: someone)],
                                    subject: .token(listed: false), sale: .sellReverted)
            return ContractReading.card(risk, chain: base, listed: false)
        }
    }

    /// `-rolar` (com `-estado grade`): a grade abre rolada ate o fim; `-rolar <estado>`, com esse estado no alto. Assim os
    /// estados de baixo tambem saem na captura (14/12/2026).
    static var scrollTarget: String? {
        let arguments = DebugDemo.arguments
        guard let index = arguments.firstIndex(of: "-rolar") else { return nil }
        let next = arguments.indices.contains(index + 1) ? arguments[index + 1] : ""
        return next.isEmpty || next.hasPrefix("-") ? "fim" : next
    }

    var body: some View {
        ScrollViewReader { proxy in
            grid
                .task {
                    guard let target = Self.scrollTarget else { return }
                    try? await Task.sleep(for: .milliseconds(800))
                    if target == "fim" { proxy.scrollTo("fim", anchor: .bottom) } else { proxy.scrollTo(target, anchor: .top) }
                }
        }
    }

    private var grid: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.lg) {
                ForEach(Self.state == "grade" ? Self.states : [Self.state], id: \.self) { state in
                    VStack(alignment: .leading, spacing: 0) {
                        ContractReadingSection(asset: Self.asset, fixed: Self.card(for: state))
                        if state == "adicionar-vermelho" {
                            ContractReadingAddActions(asset: Self.asset, card: Self.card(for: state), confirming: $confirming, onDecline: {}, onAdd: {})
                                .padding(.top, Space.lg)
                            TertiaryButton(title: String(localized: "Voltar e corrigir")) {}
                                .frame(maxWidth: .infinity)
                                .padding(.top, Space.xs)
                        }
                    }
                    .id(state)
                }
                Color.clear.frame(height: 1).id("fim")
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, Space.lg)
            .padding(.bottom, Space.xl)
        }
        .background(Palette.void.ignoresSafeArea())
    }
}

/// A revisao de uma troca de 0,05 ETH por um token fora da lista na Base, com o mesmo desenho da
/// revisao de verdade (`TradeReviewFlow`: cabecalho, titulo, linhas do plano, a leitura e os avisos do
/// plano, e o botao no rodape), sem rede. `-estado vermelho|ambar`; `-aceito` ja marca a caixa.
struct DemoTradeReading: View {
    @State private var card: ContractReadingCard?
    @State private var accepted = DebugDemo.arguments.contains("-aceito")

    var body: some View {
        let state = DemoContractReading.state == "ambar" ? "ambar-compra" : DemoContractReading.state
        let review = PlanReview(kind: .swap, title: String(localized: "Trocar \("0,05 ETH") por \("DEMO")"),
                                lines: [.init(String(localized: "Rede"), "Base"), .init(String(localized: "Vende"), "0,05 ETH")])
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                TradeDirectionHeader(sell: .native(.base), buy: DemoContractReading.asset, sellAmount: BigUInt(50_000_000_000_000_000), buyMinimum: nil)
                    .padding(.bottom, Space.lg)
                Text(review.title).typeStyle(.title).foregroundStyle(Palette.ink)
                PlanDetailLines(review: review, extra: [(String(localized: "De"), "Carteira principal")]).padding(.top, Space.lg)
                TradeContractReading(buy: DemoContractReading.asset, purchase: nil, card: $card, accepted: $accepted,
                                     fixed: DemoContractReading.card(for: state))
                    .padding(.top, Space.lg)
                    .padding(.bottom, Space.md)
                Banner(kind: .caution, title: PlanWarningText.text(.publicMempool, chain: .base)).padding(.top, Space.sm)
            }
            .padding(.horizontal, Space.gutter).padding(.top, Space.xl).padding(.bottom, Space.lg)
        }
        .safeAreaInset(edge: .bottom) {
            PrimaryButton(title: String(localized: "Confirmar troca"), enabled: !TradeContractReading.blocks(card, accepted: accepted),
                          loading: TradeContractReading.waits(card), light: card?.riskConsent != nil) {}
                .padding(.horizontal, Space.gutter).padding(.top, Space.sm).padding(.bottom, Space.xs)
                .background(Palette.void)
        }
        .background(Palette.void.ignoresSafeArea())
    }
}

/// A revisao de um envio de 0,5 ETH para um contrato, com o desenho da revisao de verdade (`SendFlow`: titulo,
/// placa do destino, linhas, a leitura do destino com o aviso de contrato dentro, o aceite e o deslizar), sem
/// rede. `-estado vermelho|lendo|erro`.
struct DemoSendReading: View {
    @State private var acknowledged = false

    var body: some View {
        let risk = ContractRisk(findings: [.selfDestruct, .upgradeableProxy(kind: .eip1967, implementation: nil, admin: DemoContractReading.someone),
                                           .implementationMissing(nil), .owner(DemoContractReading.someone)], subject: .destination)
        let card: ContractReadingCard = switch DemoContractReading.state {
        case "lendo": ContractReading.destinationReading
        case "erro": ContractReading.destinationFailed
        default: ContractReading.destinationCard(risk)
        }
        let review = PlanReview(kind: .send, title: String(localized: "Enviar \("0,5 ETH")"),
                                lines: [.init(String(localized: "Para"), "0x9d8A62f656a8d1615C1294fd71e9CFb3E4855A4F", verbatim: true, role: .recipient),
                                        .init(String(localized: "Rede"), "Base"), .init(String(localized: "Taxa da rede"), "0,00002 ETH")],
                                recipient: "0x9d8A62f656a8d1615C1294fd71e9CFb3E4855A4F")
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(review.title).typeStyle(.title).foregroundStyle(Palette.ink)
                PlanVerbatimPlate(review: review, onlyDestination: true).padding(.top, Space.lg)
                PlanDetailLines(review: review, extra: [(String(localized: "De"), "Carteira principal")]).padding(.top, Space.lg)
                DestinationContractReading(chain: .base, address: "0x0", fixed: card).padding(.top, Space.sm)
            }
            .padding(.horizontal, Space.gutter).padding(.top, Space.xl).padding(.bottom, Space.lg)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: Space.sm) {
                ConsentCheckbox(checked: $acknowledged,
                                text: String(localized: "Sei que este envio não pode ser desfeito. Depois de confirmado na rede, ninguém consegue devolver, nem a Escalibur."),
                                surface: .clear, inset: 0)
                SlideToConfirm(title: review.title, enabled: acknowledged) {}
            }
            .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
            .background(Palette.void)
        }
        .background(Palette.void.ignoresSafeArea())
    }
}

struct DemoReviewPreview: View {
    var body: some View {
        let usdc = TokenRegistry.tokens.first { $0.chainID == "base" && $0.symbol == "USDC" }
        // Os mesmos textos traduzidos da revisao de verdade: a captura da loja sai em cada idioma.
        let minimum = "\(2_600.formatted()) USDC"
        let review = PlanReview(
            kind: .limitOrder, title: String(localized: "Ordem limite: vender \("1 ETH") por \("USDC")"),
            lines: [
                .init(String(localized: "Rede"), "Base"), .init(String(localized: "Vende"), "1 ETH"), .init(String(localized: "Recebe, no mínimo"), minimum),
                .init(String(localized: "Destinatário"), "0x9d8A62f656a8d1615C1294fd71e9CFb3E4855A4F", verbatim: true),
                .init(String(localized: "Contrato da CoW"), "0x9008D19f58AAbD9eD0D60971565AA8510560ab41", verbatim: true),
                .init(String(localized: "Autorizado a gastar"), "0xC92E8bdf79f0507f65a392b0ab4667716BFE0110", verbatim: true),
                .init(String(localized: "Taxa da Escalibur"), String(localized: "Sem taxa da Escalibur")),
            ],
            transactionCount: 2
        )
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                TradeDirectionHeader(sell: .native(.base), buy: usdc, sellAmount: BigUInt.power(of: 10, 18),
                                     buyMinimum: BigUInt(2_600) * BigUInt.power(of: 10, 6))
                    .padding(.bottom, Space.lg)
                Text(review.title).typeStyle(.title).foregroundStyle(Palette.ink)
                PlanVerbatimPlate(review: review, collapsible: true).padding(.top, Space.lg)
                PlanDetailLines(review: review).padding(.top, Space.lg)
            }
            .padding(.horizontal, Space.gutter).padding(.top, Space.xl)
        }
        .safeAreaInset(edge: .bottom) {
            PrimaryButton(title: String(localized: "Criar ordem limite")) {}.padding(.horizontal, Space.gutter).padding(.bottom, Space.xs)
        }
        .background(Palette.void.ignoresSafeArea())
    }
}

/// `-tela widgets`: os cinco tamanhos do widget com o arquivo que o app gravou (ou o
/// exemplo), na medida de um iPhone de 6,9 polegadas, para conferir sem montar a tela
/// bloqueada do simulador.
struct WidgetPreviewScreen: View {
    var body: some View {
        let snapshot = WidgetSnapshot.read()
        let entry = PriceEntry(date: .now, snapshot: snapshot ?? .sample,
                               logo: WidgetSnapshot.logo.flatMap { UIImage(contentsOfFile: $0.path) })
        ScrollView {
            VStack(spacing: 18) {
                Text(snapshot == nil ? "Exemplo (sem arquivo)" : "Arquivo do widget: \(snapshot?.coinID ?? "")")
                    .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                // Tela bloqueada: sobre um papel de parede escuro, como o sistema mostra.
                VStack(spacing: 12) {
                    PriceWidgetView(entry: entry, family: .accessoryInline).frame(width: 240, height: 22)
                    Text("09:41").font(.system(size: 86, weight: .bold, design: .rounded)).foregroundStyle(.white.opacity(0.9))
                    HStack(spacing: 10) {
                        PriceWidgetView(entry: entry, family: .accessoryCircular).frame(width: 76, height: 76)
                        PriceWidgetView(entry: entry, family: .accessoryRectangular).frame(width: 172, height: 76)
                    }
                    .foregroundStyle(.white)
                }
                .padding(20)
                .frame(maxWidth: .infinity)
                .background(LinearGradient(colors: [Color(hex: 0x3A1030), Color(hex: 0x101018)], startPoint: .top, endPoint: .bottom))
                .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                HStack(spacing: 16) {
                    PriceWidgetView(entry: entry, family: .systemSmall).padding(16)
                        .frame(width: 170, height: 170).background(WidgetColor.void)
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    Spacer(minLength: 0)
                }
                PriceWidgetView(entry: entry, family: .systemMedium).padding(16)
                    .frame(width: 364, height: 170).background(WidgetColor.void)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
            .padding(Space.gutter)
        }
        .background(Color(hex: 0x2A2A30).ignoresSafeArea())
    }
}

/// `-teste-listagem-cofre` e `-teste-listagem-cofre-nova` (revisao de 26/11/2026): ao abrir o app, sem destravar nada,
/// roda uma vez a listagem do chaveiro de antes (sem contexto mudo) ou a nova, e mostra no alto da tela so a contagem e o
/// codigo do chaveiro. Serve para ver no iPhone se e a listagem antiga que abre o alerta "Enter Password for Escalibur",
/// e se a nova nao abre e ainda acha as carteiras. Nenhum nome de conta nem conteudo aparece.
struct KeychainListingProbe: View {
    @State private var line: String?

    private static var mode: String? {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-teste-listagem-cofre-nova") { return "nova" }
        if arguments.contains("-teste-listagem-cofre") { return "antiga" }
        return nil
    }

    var body: some View {
        Group {
            if let line {
                Text(verbatim: line)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Palette.onLime)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Palette.lime))
                    .padding(.top, 54)
                    .accessibilityIdentifier("teste-listagem-cofre")
            }
        }
        .task {
            guard let mode = Self.mode else { return }
            let diagnosis = await Task.detached {
                KeyServices.debugListingDiagnosis(new: mode == "nova")
            }.value
            line = Self.describe(mode, diagnosis)
        }
    }

    static func describe(_ mode: String, _ d: KeychainStore.ListingDiagnosis) -> String {
        let path = d.path.map { $0 == .muteContext ? " (contexto mudo)" : " (pulando o protegido)" } ?? ""
        guard let items = d.items, let wallets = d.wallets else { return "listagem \(mode): erro \(d.status)" }
        return "listagem \(mode)\(path): \(wallets) carteiras, \(items) itens, codigo \(d.status)"
    }
}

/// O transporte de `-rede-gravada` (`DebugDemo.recordedNetwork`): responde so os pedidos GET destes enderecos, exatamente
/// como o app os monta, com o arquivo da resposta real; o resto (outro endereco, outro metodo, arquivo que falta) falha
/// como sem internet. Os arquivos ficam em App/EscaliburWalletUITests/Fixtures/rede-gravada, gravados com o curl destes
/// mesmos enderecos (publicos, sem chave e sem nada do dono): `curl -fsS --proto '=https' -o <arquivo> '<endereco>'`.
final class RecordedNetwork: URLProtocol, @unchecked Sendable {
    /// Endereco, como sai do app, e o arquivo da resposta.
    static let answers: [String: String] = [
        // A lista do Mercado (MarketService.geckoMarkets), em real: o simulador dos testes e pt_BR.
        "https://api.coingecko.com/api/v3/coins/markets?vs_currency=brl&order=market_cap_desc&per_page=100&page=1&sparkline=true&price_change_percentage=24h&precision=full":
            "coingecko-mercado-brl.json",
        // As redes da SHIB pelas duas fontes (CoinCatalog.coinAllNetworks): a moeda no CoinGecko, a busca e a moeda no CoinPaprika.
        "https://api.coingecko.com/api/v3/coins/shiba-inu?localization=false&tickers=false&market_data=false&community_data=false&developer_data=false&sparkline=false":
            "coingecko-moeda-shiba-inu.json",
        "https://api.coinpaprika.com/v1/search/?q=SHIB&c=currencies&limit=20": "coinpaprika-busca-shib.json",
        "https://api.coinpaprika.com/v1/coins/shib-shiba-inu": "coinpaprika-moeda-shib-shiba-inu.json",
        // A cotacao do bitcoin em cada moeda (`Portfolio.bitcoinPrices`): tocar no preco da moeda troca real e dolar so com ela.
        // Pela rede de verdade, no teste completo, o CoinGecko e o CoinPaprika nao respondiam e o toque nao fazia nada (c-112).
        "https://api.coingecko.com/api/v3/simple/price?ids=bitcoin&vs_currencies=brl&include_24hr_change=true&precision=full":
            "coingecko-preco-bitcoin-brl.json",
        "https://api.coingecko.com/api/v3/simple/price?ids=bitcoin&vs_currencies=usd&include_24hr_change=true&precision=full":
            "coingecko-preco-bitcoin-usd.json",
        "https://api.coingecko.com/api/v3/simple/price?ids=bitcoin&vs_currencies=eur&include_24hr_change=true&precision=full":
            "coingecko-preco-bitcoin-eur.json",
        // O detalhe do bitcoin na pagina da moeda (MarketService.geckoDetails, pela `MarketFacts`): faixa de 24 horas, maxima
        // historica, oferta e "Sobre". Pela rede de verdade, no teste completo, as duas fontes falhavam e a pagina ficava sem eles (c-117).
        "https://api.coingecko.com/api/v3/coins/bitcoin?localization=true&tickers=false&market_data=true&community_data=false&developer_data=false&sparkline=false":
            "coingecko-detalhe-bitcoin.json",
    ]

    /// A pasta das respostas, do argumento `-rede-gravada <pasta>`.
    static let folder: URL? = {
        let arguments = DebugDemo.arguments
        guard let index = arguments.firstIndex(of: "-rede-gravada"), arguments.indices.contains(index + 1) else { return nil }
        return URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
    }()

    /// `-rede-gravada-atraso <segundos>` (de 0 a 10): cada resposta gravada espera esse tempo antes de chegar, para o teste de
    /// interface ver, sem corrida, o estado de espera de quem pergunta (o "Conferindo o contrato…" da troca, 11/12/2026).
    static let delay: TimeInterval = {
        let arguments = DebugDemo.arguments
        guard let index = arguments.firstIndex(of: "-rede-gravada-atraso"), arguments.indices.contains(index + 1),
              let seconds = TimeInterval(arguments[index + 1]) else { return 0 }
        return min(max(seconds, 0), 10)
    }()

    private let lock = NSLock()
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard Self.delay > 0 else { return answer() }
        // A resposta volta na thread que chamou `startLoading`, como o `URLProtocol` pede.
        nonisolated(unsafe) let thread = Thread.current
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.delay) { [self] in
            perform(#selector(answerLater), on: thread, with: nil, waitUntilDone: false, modes: [RunLoop.Mode.common.rawValue])
        }
    }

    @objc private func answerLater() {
        guard !lock.withLock({ stopped }) else { return }
        answer()
    }

    private func answer() {
        guard request.httpMethod == "GET", let url = request.url, let name = Self.answers[url.absoluteString], let folder = Self.folder,
              let body = try? Data(contentsOf: folder.appendingPathComponent(name)),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json", "Content-Length": String(body.count)])
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { lock.withLock { stopped = true } }
}

/// `-rolar-refazer` (com `-tela limite-livre` ou `limite-livre-lendo`): o Limite abre rolado com o fim do "Refazer quando
/// vencer" (a explicacao inteira) logo acima do botao do rodape, para a captura de que nada fica por baixo dele (14/12/2026).
struct DemoScrollToRenew: View {
    var body: some View {
        ScrollViewReader { proxy in
            Color.clear.id("demo-refazer")
                .task {
                    guard DebugDemo.arguments.contains("-rolar-refazer") else { return }
                    try? await Task.sleep(for: .milliseconds(1500))
                    proxy.scrollTo("demo-refazer", anchor: .bottom)
                }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
/// As carteiras de exemplo de "Todas as carteiras": sem endereco (a leitura conjunta nao tem o que pedir), com o ultimo saldo
/// so na memoria. "Reserva" lida ha 3 h (a idade aparece na escolha da carteira e na folha do ativo; o alto diz "Saldo
/// total"), "Viagem" lida agora, "Cofre" com passphrase (lida ha 26 h), "Observada" so de observar (fora do total).
enum DemoAllWallets {
    @MainActor
    static func prepare(_ session: AppSession, on: Bool) {
        let now = Date()
        func wallet(_ name: String, kind: WalletMeta.Kind = .phrase(wordCount: 12), passphrase: Bool = false) -> WalletMeta {
            if let existing = session.metadata.wallets.first(where: { $0.name == name }) { return existing }
            var wallet = WalletMeta(id: UUID(), name: name, kind: kind, origin: kind == .phrase(wordCount: 12) ? .importedPhrase : .watch,
                                    createdAt: now, accounts: [], fingerprint: nil, hasPassphrase: passphrase, backupConfirmedAt: now)
            wallet.foreignControlCheckedAt = now
            if passphrase { wallet.passphraseConfirmedAt = now }
            session.metadata.wallets.append(wallet)
            return wallet
        }
        func ten(_ power: Int) -> BigUInt { BigUInt.power(of: 10, power) }
        func balance(_ chain: Chain, _ holdings: [Holding], at date: Date) -> ChainBalance {
            ChainBalance(chainID: chain.id, holdings: holdings, accountExists: true, unknownTokenCount: 0, fetchedAt: date)
        }
        let usdt = TokenRegistry.tokens.first { $0.chainID == "ethereum" && $0.symbol == "USDT" }
        let reserve = wallet("Reserva")
        let threeHours = now.addingTimeInterval(-3 * 3_600)
        session.metadata.balanceCache[reserve.id] = [
            "bitcoin": balance(.bitcoin, [Holding(asset: .native(.bitcoin), amount: BigUInt(4_200_000))], at: threeHours),
            "ethereum": balance(.ethereum, [Holding(asset: .native(.ethereum), amount: BigUInt(12) * ten(17))]
                                + (usdt.map { [Holding(asset: $0, amount: BigUInt(2_500) * ten(6))] } ?? []), at: threeHours),
            "solana": balance(.solana, [Holding(asset: .native(.solana), amount: BigUInt(18) * ten(9))], at: threeHours),
        ]
        let trip = wallet("Viagem")
        session.metadata.balanceCache[trip.id] = [
            "ethereum": balance(.ethereum, [Holding(asset: .native(.ethereum), amount: BigUInt(3) * ten(17))]
                                + (usdt.map { [Holding(asset: $0, amount: BigUInt(400) * ten(6))] } ?? []), at: now),
        ]
        // Com passphrase (o cadeado no icone): nunca entra na leitura conjunta, fica com o saldo de ontem.
        let vault = wallet("Cofre", passphrase: true)
        session.metadata.balanceCache[vault.id] = [
            "bitcoin": balance(.bitcoin, [Holding(asset: .native(.bitcoin), amount: BigUInt(8_000_000))], at: now.addingTimeInterval(-26 * 3_600)),
        ]
        let watched = wallet("Observada", kind: .watch(chainID: "bitcoin"))
        session.metadata.balanceCache[watched.id] = [
            "bitcoin": balance(.bitcoin, [Holding(asset: .native(.bitcoin), amount: BigUInt(15_000_000))], at: now),
        ]
        // A Atividade de todas (17/12/2026): o ultimo historico guardado de cada uma, so na memoria. A "Observada" nunca foi
        // lida: a Atividade diz "Sem Observada: abra a carteira para ler".
        var serial = 0
        func move(_ direction: ActivityEntry.Direction, _ chain: Chain, _ asset: Asset, _ amount: BigUInt, hoursAgo: Double,
                  to counterparty: String) -> CachedActivity {
            serial += 1
            let hash = String(repeating: "e5", count: 28) + String(format: "%08x", UInt32(serial))
            let prefix = direction == .received ? "recebido" : "enviado"
            return CachedActivity(ActivityEntry(id: "\(prefix)-\(chain.id)-\(hash)", chainID: chain.id, direction: direction, asset: asset,
                                                amount: amount, counterparty: counterparty, date: now.addingTimeInterval(-hoursAgo * 3_600),
                                                status: .confirmed, fee: nil, hash: hash, suspicious: false))
        }
        let evm = "0x8Ba1f109551bD432803012645Ac136ddd64DBA72", btcAddress = "bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq"
        var activity = session.metadata.activityCache ?? [:]
        var fetched = session.metadata.activityFetched ?? [:]
        activity[reserve.id] = [
            move(.received, .bitcoin, .native(.bitcoin), BigUInt(1_200_000), hoursAgo: 3.5, to: btcAddress),
            move(.received, .solana, .native(.solana), BigUInt(6) * ten(9), hoursAgo: 30, to: "7EcDhSYGxXyscszYEp35KHN8vvw3svAuLKTzXwCFLtV"),
        ] + (usdt.map { [move(.sent, .ethereum, $0, BigUInt(150) * ten(6), hoursAgo: 52, to: evm)] } ?? [])
        activity[trip.id] = [move(.sent, .ethereum, .native(.ethereum), BigUInt(5) * ten(16), hoursAgo: 0.6, to: evm)]
            + (usdt.map { [move(.received, .ethereum, $0, BigUInt(400) * ten(6), hoursAgo: 20, to: evm)] } ?? [])
        activity[vault.id] = [move(.received, .bitcoin, .native(.bitcoin), BigUInt(8_000_000), hoursAgo: 27, to: btcAddress)]
        for id in [reserve.id, trip.id, vault.id] {
            fetched[id] = Dictionary(uniqueKeysWithValues: Set((activity[id] ?? []).map(\.chainID)).map {
                ($0, ActivityFetch(at: now.addingTimeInterval(-3 * 3_600), balanceMark: nil, empty: false))
            })
        }
        session.metadata.activityCache = activity
        session.metadata.activityFetched = fetched
        // As ordens limite que esperam o dono (auditoria de 17/12/2026): na "Reserva", uma troca em curso e uma vencida; a soma
        // diz "Reserva: 2 ordens limite esperando você".
        var orders = (session.metadata.limitRenewals ?? []).filter { $0.walletID != reserve.id }
        var swap = LimitRenewal(orderID: "0xdem0n0va", walletID: reserve.id, chainID: Chain.base.id, sellAssetID: "base",
                                buyAssetID: "base", amountIn: ten(16), minimumOut: ten(6), validFor: 7 * 86_400,
                                expiresAt: now.addingTimeInterval(7 * 86_400))
        swap.replacement = LimitRenewal.Replacement(oldOrderID: "0xdem0ve1ha", oldVenue: .cow, shownSold: 0)
        orders.append(swap)
        orders.append(LimitRenewal(orderID: "0xdem0vencida", walletID: reserve.id, chainID: Chain.base.id, sellAssetID: "base",
                                   buyAssetID: "base", amountIn: ten(16), minimumOut: ten(6), validFor: 86_400,
                                   expiresAt: now.addingTimeInterval(-3_600)))
        session.metadata.limitRenewals = orders
        session.metadata.settings.allWallets = on ? true : nil
    }
}
#endif
