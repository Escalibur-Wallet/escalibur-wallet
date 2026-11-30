#if DEBUG
import EscaliburChains
import EscaliburCold
import EscaliburCore
import SwiftUI

/// Os ganchos de demonstracao da carteira fria no simulador, que nao tem NFC: `-demo -fria` poe uma Escalibur Cold de
/// mentira na lista (as contas sao as da carteira de teste publica, uma chave de aparelho inventada, sem credencial), e
/// `-tela fria-<nome>` abre cada tela da galeria. So em compilacao de depuracao com a fria ligada.
struct ColdDemoRoute: Identifiable { let id: String }

enum ColdDemo {
    static let deviceKey = [UInt8](repeating: 0x11, count: 32)

    /// `-fria`: a carteira fria de demonstracao, com as contas de Bitcoin e EVM da carteira de teste, e um registro.
    @MainActor
    static func prepare(_ session: AppSession) async {
        guard DebugDemo.arguments.contains("-fria") else { return }
        if let existing = session.coldWallet(device: deviceKey) {
            // A versao informada como a do firmware de hoje (campo 200), mesmo num simulador com a fria de antes dele.
            if let index = session.metadata.wallets.firstIndex(where: { $0.id == existing.id }), existing.coldFirmwareBase == nil {
                session.metadata.wallets[index].coldFirmware = "0.1.0"
                session.metadata.wallets[index].coldFirmwareBase = "2.13.1"
                try? session.persist()
            }
            if DebugDemo.arguments.contains("-fria-escolhida") { session.select(existing) }
            return
        }
        guard let hot = session.metadata.wallets.first(where: { !$0.isWatchOnly }) else { return }
        let ids = Set(ColdDevice.readableChains.map(\.id))
        let accounts = ColdAccounts(accounts: hot.accounts.filter { ids.contains($0.chainID) }, rootFingerprint: nil, firmware: "0.1.0",
                                    firmwareBase: "2.13.1")
        let selected = session.metadata.selectedWalletID
        guard let wallet = try? session.addColdWallet(device: deviceKey, accounts: accounts, name: "Escalibur Cold") else { return }
        // `-fria-escolhida`: a fria e a carteira aberta; sem isso, a principal continua.
        if !DebugDemo.arguments.contains("-fria-escolhida"), let selected { session.metadata.selectedWalletID = selected; try? session.persist() }
        try? await ColdServices.tapLog.append(contentsOf: records(wallet.id))
    }

    /// Um registro como o da galeria: o pareamento em 3 toques, um que saiu antes do fim, e a busca das contas.
    static func records(_ walletID: UUID?) -> [ColdTapRecord] {
        let now = Date()
        func counters(_ to: [(String, Int)], _ from: [(String, Int)], apdus: Int, out: Int, back: Int) -> ColdTapCounters {
            var c = ColdTapCounters()
            c.apdus = apdus
            c.apduBytesToDevice = out
            c.apduBytesFromDevice = back
            c.messagesToDevice = to.map { ColdTapMessage(name: $0.0, bytes: $0.1) }
            c.messagesFromDevice = from.map { ColdTapMessage(name: $0.0, bytes: $0.1) }
            return c
        }
        return [
            ColdTapRecord(walletID: walletID, startedAt: now.addingTimeInterval(-20), duration: 4.2, purpose: .signScan, step: 2,
                          outcome: .completed, counters: ColdTapCounters(),
                          expectedResultBytes: 360...460, resultBytes: 402, context: String(localized: "Envio de 0,0025 BTC"), orderID: "9f3a…c21e"),
            ColdTapRecord(walletID: walletID, startedAt: now.addingTimeInterval(-40), duration: 1.5, purpose: .signDeliver, step: 1,
                          outcome: .completed,
                          counters: counters([("ChannelAllocationRequest", 8), ("HandshakeInitiationRequest", 33), ("HandshakeCompletionRequest", 154),
                                              ("escaliburPedidoInicio", 48), ("escaliburPedidoParte", 2_100)],
                                             [("ChannelAllocationResponse", 28), ("HandshakeInitiationResponse", 96), ("HandshakeCompletionResponse", 17),
                                              ("escaliburPedidoEstado", 44)],
                                             apdus: 22, out: 2_408, back: 96),
                          context: String(localized: "Envio de 0,0025 BTC"), orderID: "9f3a…c21e"),
            ColdTapRecord(walletID: walletID, startedAt: now.addingTimeInterval(-48), duration: 0.6, purpose: .signDeliver, step: 1,
                          outcome: .movedAway, counters: counters([], [], apdus: 9, out: 980, back: 48),
                          context: String(localized: "Envio de 0,0025 BTC")),
            ColdTapRecord(walletID: walletID, startedAt: now.addingTimeInterval(-60), duration: 1.6, purpose: .readAccounts, step: 1,
                          outcome: .completed,
                          counters: counters([("ChannelAllocationRequest", 8), ("HandshakeInitiationRequest", 33), ("HandshakeCompletionRequest", 154),
                                              ("thpEndRequest", 0), ("thpCreateNewSession", 0), ("getPublicKey", 22), ("ethereumGetPublicKey", 14)],
                                             [("ChannelAllocationResponse", 28), ("HandshakeInitiationResponse", 96), ("HandshakeCompletionResponse", 17),
                                              ("thpEndResponse", 0), ("success", 0), ("publicKey", 198), ("ethereumPublicKey", 190)],
                                             apdus: 24, out: 412, back: 1_184)),
            ColdTapRecord(walletID: walletID, startedAt: now.addingTimeInterval(-180), duration: 1.1, purpose: .pairing, step: 3,
                          outcome: .completed,
                          counters: counters([("thpCodeEntryCpaceHostTag", 70), ("thpCredentialRequest", 36), ("thpEndRequest", 0)],
                                             [("thpCodeEntrySecret", 34), ("thpCredentialResponse", 120), ("thpEndResponse", 0)],
                                             apdus: 14, out: 388, back: 412)),
            ColdTapRecord(walletID: walletID, startedAt: now.addingTimeInterval(-260), duration: 0.9, purpose: .pairing, step: 2,
                          outcome: .completed,
                          counters: counters([("thpSelectMethod", 2), ("thpCodeEntryChallenge", 18)],
                                             [("thpPairingRequestApproved", 0), ("thpCodeEntryCommitment", 34), ("thpCodeEntryCpaceTrezor", 34)],
                                             apdus: 12, out: 164, back: 220)),
            ColdTapRecord(walletID: walletID, startedAt: now.addingTimeInterval(-300), duration: 0.4, purpose: .pairing, step: 2,
                          outcome: .movedAway, counters: counters([], [], apdus: 3, out: 9, back: 5)),
            ColdTapRecord(walletID: walletID, startedAt: now.addingTimeInterval(-340), duration: 1.3, purpose: .pairing, step: 1,
                          outcome: .completed,
                          counters: counters([("ChannelAllocationRequest", 8), ("HandshakeInitiationRequest", 33), ("HandshakeCompletionRequest", 64),
                                              ("thpPairingRequest", 30)],
                                             [("ChannelAllocationResponse", 28), ("HandshakeInitiationResponse", 96), ("HandshakeCompletionResponse", 17)],
                                             apdus: 16, out: 210, back: 160)),
        ]
    }

    /// O destino dos envios de demonstracao (o do BIP-173, valido) e o envio da galeria: 0,0025 BTC.
    static let destination = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4"

    /// Um envio de Bitcoin de verdade, montado pelo planejador do app sobre a conta da fria, com uma moeda numa anterior
    /// de mentira (o simulador nao fala com a rede): para a revisao e os pedidos das telas de demonstracao.
    static func sendPlan(_ wallet: WalletMeta) -> SigningPlan? {
        guard let btc = wallet.account(.bitcoin), let xpub = btc.accountXPub,
              let receive = try? xpub.derive([0, 0]), let change = try? xpub.derive([1, 0]),
              let changeAddress = try? Address.from(publicKey: change.publicKey, chain: .bitcoin),
              let seedTx = UTXOTxID(bytes: Hash.sha256(Array("escalibur cold demo".utf8)))
        else { return nil }
        let h = DerivationPath.hardened
        let previous = UTXOTransaction(
            version: 2, inputs: [UTXOTxIn(outpoint: UTXOOutpoint(txid: seedTx, vout: 0), scriptSig: [0x51], sequence: 0xFFFF_FFFF)],
            outputs: [UTXOTxOut(value: 4_821_055, scriptPubKey: UTXOInputKind.p2wpkh.scriptPubKey(publicKey: receive.publicKey))], lockTime: 0
        )
        let coin = UTXOCoin(outpoint: UTXOOutpoint(txid: previous.txid, vout: 0), previousTransaction: previous.serialized(), confirmations: 6,
                            path: DerivationPath(components: [h(84), h(0), h(0), 0, 0]), publicKey: receive.publicKey)
        let intent = UTXOSendIntent(
            destination: Address.Destination(address: destination, tag: nil), amount: .exact(250_000), feeRate: UTXOFeeRate(satPerVByte: 10),
            change: UTXOChangeAddress(address: changeAddress, path: DerivationPath(components: [h(84), h(0), h(0), 1, 0]),
                                      publicKey: change.publicKey, accountKey: xpub)
        )
        return try? UTXOPlanner.planSend(walletID: wallet.id, chain: .bitcoin, intent: intent,
                                         network: UTXONetworkState(coins: [coin], feeEstimates: [UTXOFeeRate(satPerVByte: 12), UTXOFeeRate(satPerVByte: 9)],
                                                                   tipHeight: 968_620))
    }

    /// O que a espera mostra no envio da galeria, com os valores no formato do idioma (0,0025 em PT, 0.0025 em EN).
    static func summary(passphrase: Bool = false, risk: Bool = false, swap: Bool = false) -> ColdSignModel.Summary {
        if swap {
            let usdt = Fmt.crypto(BigUInt(500_000_000), decimals: 6, symbol: "USDT", style: .full)
            return ColdSignModel.Summary(title: String(localized: "Troca de \(usdt) por ETH"), amount: usdt, destination: destination,
                                         fee: Fmt.crypto(BigUInt(400_000_000_000_000), decimals: 18, symbol: "ETH", style: .full), network: "Ethereum",
                                         parts: 1, hasPassphrase: false, riskMarked: false, context: String(localized: "Troca de \(usdt)"))
        }
        let amount = Fmt.crypto(BigUInt(250_000), decimals: 8, symbol: "BTC", style: .full)
        return ColdSignModel.Summary(title: String(localized: "Enviar \(amount)"), amount: amount, destination: destination,
                                     fee: Fmt.crypto(BigUInt(1_410), decimals: 8, symbol: "BTC", style: .full), network: "Bitcoin", parts: 38,
                                     hasPassphrase: passphrase, riskMarked: risk, context: String(localized: "Envio de \(amount)"))
    }

    /// A espera dos envios de Tron, XRP e Stellar pela fria (lote 5): o valor, o destino e a taxa como vao ao aparelho. No
    /// TRX a taxa nao vai no pedido e o aparelho nao mostra.
    static func ledgerSummary(_ name: String) -> ColdSignModel.Summary? {
        let (amount, destination, fee, network): (String, String, String, String)
        switch name {
        case "fria-enviar-conferir-tron":
            (amount, destination, fee, network) = (Fmt.crypto(BigUInt(150_000_000), decimals: 6, symbol: "TRX", style: .full),
                                                   "TJRabPrwbZy45sbavfcjinPJC18kjpRTv8", String(localized: "Não aparece no aparelho"), "Tron")
        case "fria-enviar-conferir-usdt":
            (amount, destination, fee, network) = (Fmt.crypto(BigUInt(25_000_000), decimals: 6, symbol: "USDT", style: .full),
                                                   "TJRabPrwbZy45sbavfcjinPJC18kjpRTv8",
                                                   Fmt.crypto(BigUInt(30_000_000), decimals: 6, symbol: "TRX", style: .full), "Tron")
        case "fria-enviar-conferir-xrp":
            (amount, destination, fee, network) = (Fmt.crypto(BigUInt(42_000_000), decimals: 6, symbol: "XRP", style: .full),
                                                   "rBKz5MC2iXdoS3XgnNSYmF69K1Yo4NS3Ws", Fmt.crypto(BigUInt(12), decimals: 6, symbol: "XRP", style: .full),
                                                   "XRP Ledger")
        case "fria-enviar-conferir-xlm":
            (amount, destination, fee, network) = (Fmt.crypto(BigUInt(250_000_000), decimals: 7, symbol: "XLM", style: .full),
                                                   "GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN",
                                                   Fmt.crypto(BigUInt(100), decimals: 7, symbol: "XLM", style: .full), "Stellar")
        default:
            return nil
        }
        return ColdSignModel.Summary(title: String(localized: "Enviar \(amount)"), amount: amount, destination: destination, fee: fee,
                                     network: network, parts: 1, hasPassphrase: false, riskMarked: false,
                                     context: String(localized: "Envio de \(amount)"))
    }

    @MainActor
    static func signModel(_ name: String, wallet: WalletMeta?, close: @escaping () -> Void) -> ColdSignModel? {
        guard let wallet else { return nil }
        let plan = sendPlan(wallet)
        let orders = plan.flatMap { try? ColdOrderBuilder.build($0) } ?? []
        let screens: [String: ColdSignModel.Screen] = [
            "fria-enviar-encostar": .deliver(step: 1, of: 1), "fria-enviar-grande": .deliver(step: 1, of: 3),
            "fria-enviar-conferir": .onDevice, "fria-enviar-passphrase": .onDevice, "fria-enviar-risco": .onDevice,
            "fria-enviar-ler": .scan, "fria-enviar-ler-meio": .scan, "fria-enviar-ler-parado": .scan, "fria-enviar-ler-outro": .scan,
            "fria-enviar-ler-camera": .scan, "fria-enviar-nao-abriu": .problem(.codeDidNotOpen), "fria-enviar-recusado": .declined,
            "fria-enviar-saiu1": .problem(.movedAway),
            "fria-enviar-outro": .problem(.wrongDevice),
            "fria-enviar-bloqueou": .problem(.locked), "fria-enviar-cancelar": .deliver(step: 1, of: 1),
            "fria-enviar-venceu": .problem(.deadlinePassed),
            "fria-enviar-formato": .problem(.formatPending), "fria-enviar-nao-confere": .problem(.signatureMismatch),
            "fria-troca-passos1": .steps, "fria-troca-passos2": .steps,
            "fria-enviar-conferir-tron": .onDevice, "fria-enviar-conferir-usdt": .onDevice, "fria-enviar-conferir-xrp": .onDevice,
            "fria-enviar-conferir-xlm": .onDevice,
        ]
        guard let screen = screens[name] else { return nil }
        let swap = name.hasPrefix("fria-troca")
        let model = ColdSignModel(plan: plan, orders: orders,
                                  summary: ledgerSummary(name)
                                    ?? summary(passphrase: name == "fria-enviar-passphrase", risk: name == "fria-enviar-risco", swap: swap),
                                  wallet: wallet, start: screen, onSigned: { _ in close() }, onClose: close)
        model.showDemo(deliveryTaps: name == "fria-enviar-grande" ? 3 : 1, current: name == "fria-troca-passos2" ? 1 : 0)
        if name == "fria-enviar-cancelar" { model.confirmingCancel = true }
        // A leitura sem camera (o simulador nao tem): parada em um ponto da galeria.
        if screen == .scan {
            model.markDemo()
            switch name {
            case "fria-enviar-ler-meio": model.showDemoScan(received: 4, total: 7, hint: nil)
            case "fria-enviar-ler-parado": model.showDemoScan(received: 4, total: 7, hint: .notSeeing)
            case "fria-enviar-ler-outro": model.showDemoScan(received: 0, total: nil, hint: .otherOrder)
            default: break
            }
        }
        return model
    }

    static func checkScreen(_ name: String) -> ColdCheckModel.Screen {
        switch name {
        case "fria-conferir-comparar": return .compare
        case "fria-conferir-diferente": return .different
        case "fria-conferir-sem-tela": return .problem(.deviceCannotShow)
        default: return .tap
        }
    }

    /// A tela de cada nome.
    @MainActor @ViewBuilder
    static func view(_ name: String, session: AppSession, close: @escaping () -> Void) -> some View {
        let cold = session.metadata.wallets.first(where: \.isCold)
        let bitcoin = cold?.account(.bitcoin)?.address ?? destination
        switch name {
        case "fria-enviar-rede":
            ColdUnsupportedNetwork(chain: .solana, close: close)
        case "fria-enviar-chave":
            ColdUnsupportedNetwork(chain: .tron, missingKey: true, close: close)
        case _ where name.hasPrefix("fria-enviar-") || name.hasPrefix("fria-troca-passos"):
            if let model = signModel(name, wallet: cold, close: close) { ColdSignFlow(model: model) }
        case "fria-troca-revisao", "fria-ponte-revisao":
            ColdSwapReviewDemo(bridge: name == "fria-ponte-revisao", close: close)
        case "fria-conferir-encostar", "fria-conferir-comparar", "fria-conferir-diferente", "fria-conferir-sem-tela":
            ColdCheckAddressFlow(model: ColdCheckModel(chain: .bitcoin, address: bitcoin, wallet: cold, start: checkScreen(name)), close: close)
        case "fria-receber":
            ReceiveSheet(preselected: .native(.bitcoin))
        case "fria-firmware", "fria-firmware-antigo":
            NavigationStack {
                // `fria-firmware-antigo`: um aparelho que respondeu sem `escalibur_version` (firmware de antes de 25/11/2026).
                ColdFirmwareView(reported: name == "fria-firmware-antigo" ? ColdFirmwareText.older : (cold?.coldFirmwareShown ?? "0.1.0"),
                                 latest: ColdFirmwareCatalog.Release(version: "1.1.0",
                                                                     fingerprint: "a41f09c27be3d1509e2f44a813c07d6b52e8a0f16c3d9b27e05a4c81f7290db3"))
            }
        case "fria-ajuda":
            NavigationStack { ColdHelpView() }
        case "fria-registro":
            NavigationStack { ColdTapLogView(walletID: cold?.id ?? UUID(), preview: records(cold?.id)) }
        case "fria-registro-vazio":
            NavigationStack { ColdTapLogView(walletID: UUID(), preview: []) }
        case "fria-toque":
            NavigationStack { ColdTapEntryView(record: records(cold?.id)[0]) }
        case "fria-esquecer":
            ColdForgetView { _ in close() }
        case _ where name.hasPrefix("fria-imagem-"):
            ColdPictureFlow(model: pictureModel(name, wallet: cold), item: nil, close: close)
        default:
            ColdConnectFlow(start: screen(name), demoWallet: name == "fria-lendo" ? cold : nil, onFinished: close)
        }
    }

    /// `fria-imagem-<tela>`: a imagem da tela do aparelho, com uma foto desenhada aqui (o simulador nao tem galeria nem NFC).
    @MainActor
    static func pictureModel(_ name: String, wallet: WalletMeta?) -> ColdPictureModel {
        let screen: ColdPictureModel.Screen
        var received = 0
        switch name {
        case "fria-imagem-encostar": screen = .tap
        case "fria-imagem-enviando": screen = .sending; received = 24_000
        case "fria-imagem-aparelho": screen = .onDevice
        case "fria-imagem-saiu": screen = .problem(.movedAway); received = 16_000
        case "fria-imagem-ocupado": screen = .problem(.busy)
        case "fria-imagem-permitir": screen = .problem(.allowOnDevice)
        case "fria-imagem-firmware": screen = .problem(.oldFirmware)
        case "fria-imagem-sem-resposta": screen = .problem(.noResponse)
        case "fria-imagem-icloud": screen = .problem(.notFetched)
        default: screen = .crop
        }
        let model = ColdPictureModel(wallet: wallet, start: screen)
        model.showDemo(image: demoPhoto(), received: received)
        return model
    }

    /// Uma "foto" de 1200 x 900: ceu em degrade, um sol e um horizonte, para o recorte e a previa.
    static func demoPhoto() -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 1200, height: 900, bitsPerComponent: 8, bytesPerRow: 1200 * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let sky = CGGradient(colorsSpace: space, colors: [CGColor(srgbRed: 0.98, green: 0.62, blue: 0.36, alpha: 1),
                                                                CGColor(srgbRed: 0.16, green: 0.20, blue: 0.42, alpha: 1)] as CFArray,
                                   locations: [0, 1])
        else { return nil }
        context.drawLinearGradient(sky, start: CGPoint(x: 0, y: 300), end: CGPoint(x: 0, y: 900), options: [.drawsBeforeStartLocation])
        context.setFillColor(CGColor(srgbRed: 1, green: 0.86, blue: 0.55, alpha: 1))
        context.fillEllipse(in: CGRect(x: 520, y: 330, width: 160, height: 160))
        context.setFillColor(CGColor(srgbRed: 0.06, green: 0.08, blue: 0.12, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1200, height: 320))
        return context.makeImage()
    }

    static func screen(_ name: String) -> ColdConnectModel.Screen {
        switch name {
        case "fria-encostar": return .tap(.pairing, step: 1)
        case "fria-confirmar": return .confirmOnDevice(step: 2)
        case "fria-codigo": return .enterCode(step: 3)
        case "fria-conectada": return .connected
        case "fria-buscar": return .tap(.readAccounts, step: 1)
        case "fria-permitir": return .allowOnDevice(step: 2)
        case "fria-lendo": return .reading
        case "fria-erro-saiu": return .problem(.movedAway(.pairing, step: 2))
        case "fria-erro-tempo": return .problem(.timedOut(.pairing, step: 2))
        case "fria-erro-semresposta": return .problem(.noResponse(.pairing, step: 1))
        case "fria-erro-leitura-saiu": return .problem(.movedAway(.readAccounts, step: 1))
        case "fria-erro-leitura-semresposta": return .problem(.noResponse(.readAccounts, step: 1))
        case "fria-erro-pin": return .problem(.pinLocked)
        case "fria-erro-expirou": return .problem(.expired)
        case "fria-erro-codigo": return .problem(.codeMismatch)
        case "fria-erro-ja": return .problem(.alreadyConnected("Escalibur Cold"))
        case "fria-erro-recusado": return .problem(.declined)
        case "fria-erro-outro": return .problem(.wrongDevice)
        case "fria-erro-esqueceu": return .problem(.forgotten)
        case "fria-sem-nfc": return .problem(.nfcUnavailable)
        case "fria-nfc-ocupado": return .problem(.nfcBusy)
        default: return .intro
        }
    }
}
#endif
