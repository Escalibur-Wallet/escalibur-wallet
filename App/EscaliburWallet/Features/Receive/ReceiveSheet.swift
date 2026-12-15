import CoreImage
import CoreImage.CIFilterBuiltins
import EscaliburChains
import EscaliburEngines
import EscaliburNetwork
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// QR com correcao de erro nivel H, modulos quadrados, sem suavizacao.
enum QRCode {
    /// `scale`: a escala da tela onde o QR aparece (`displayScale` do SwiftUI).
    static func image(_ text: String, size: CGFloat, scale screenScale: CGFloat) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "H"
        guard let output = filter.outputImage else { return nil }
        let scale = max(1, floor(size * screenScale / output.extent.width))
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg, scale: screenScale, orientation: .up)
    }
}

/// Area de transferencia: com validade, e local (nao sincroniza com outros aparelhos). O endereco vale
/// 2 minutos; so o de receber de uma carteira sem passphrase, fora do Super Security, vai tambem para
/// o Mac pela area de transferencia da Apple (pedido do dono, 01/11/2026: ele e publico). O da carteira
/// com passphrase ligaria as duas carteiras no Mac de quem examina, e contatos, hashes e contratos
/// contam o que o dono faz (auditoria de 03/11/2026). A frase so passa por aqui depois da tela de
/// aviso (`CopyPhraseSheet`, pedido do dono de 15/10/2026), vale 1 minuto e nunca sai do iPhone.
enum Pasteboard {
    /// O Colar do app trouxe uma frase ou uma chave: a area de transferencia esvazia, para a copia nao seguir no Universal
    /// Clipboard ate o Mac nem num gerenciador de copias (revisao de seguranca, 09/11/2026).
    static func clearSecret() {
        UIPasteboard.general.items = []
    }

    /// Qualquer endereco, contrato ou hash: so no iPhone.
    static func copyAddress(_ address: String) {
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: address]], options: [
            .localOnly: true, .expirationDate: Date().addingTimeInterval(120),
        ])
    }

    /// O endereco de receber de uma carteira: vai tambem para o Mac so sem passphrase e fora do Super
    /// Security (`macAllowed`). E a unica copia sem o `localOnly` (o `verificar.sh` confere).
    @MainActor static func copyReceiveAddress(_ address: String, hasPassphrase: Bool?, session: AppSession) {
        defer { lastReceive = (address, UIPasteboard.general.changeCount) }
        guard macAllowed(session, hasPassphrase: hasPassphrase) else { return copyAddress(address) }
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: address]], options: [
            .expirationDate: Date().addingTimeInterval(120),
        ])
    }

    /// O endereco de receber copiado por ultimo, e o numero da area de transferencia logo depois (rodada 10 da auditoria 8).
    @MainActor private static var lastReceive: (address: String, change: Int)?

    /// O endereco de receber copiado sai antes do prazo quando a conta dele deixa de receber (a marca de outra chave que chegou
    /// depois da copia, a troca da TON para a W5), se a copia ainda e a nossa: ler o numero nao avisa o colar (rodada 10).
    /// `nil`: qualquer endereco (apagar tudo).
    @MainActor static func withdrawReceive(ifAmong addresses: Set<String>?) {
        guard let last = lastReceive, addresses?.contains(last.address) ?? true else { return }
        lastReceive = nil
        if UIPasteboard.general.changeCount == last.change { clearSecret() }
    }

    /// O endereco de receber desta carteira pode ir para o Mac: sem passphrase e fora do Super Security.
    @MainActor static func macAllowed(_ session: AppSession, hasPassphrase: Bool?) -> Bool {
        hasPassphrase == false && !session.hardenedModeOn
    }

    /// O chamado de suporte, para mandar pelo e-mail que a pessoa usa quando nenhum app de
    /// e-mail abre (SupportView). Dez minutos: o tempo de abrir o e-mail e colar.
    static func copyTicket(_ text: String) {
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]], options: [
            .localOnly: true,
            .expirationDate: Date().addingTimeInterval(600),
        ])
    }

    static func copyPhrase(_ words: [String]) {
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: words.joined(separator: " ")]], options: [
            .localOnly: true,
            .expirationDate: Date().addingTimeInterval(60),
        ])
    }
}

/// R1 e R2: escolher o que receber e mostrar o endereco.
struct ReceiveSheet: View {
    @Environment(AppSession.self) private var session
    @Environment(ToastCenter.self) private var toasts
    @Environment(Portfolio.self) private var portfolio
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    let preselected: Asset?
    /// Do Mercado: a moeda da pesquisa geral ja tocada la, que abre no mesmo destino da busca daqui.
    var initialResult: CoinSearchResult? = nil

    /// A rede ja liberada para mostrar o endereco: depois da conferencia da abertura, ou dos 3 s sem ela (rodadas 2 e 3 da
    /// auditoria 8). Sem liberacao, nada de endereco: antes, ele aparecia um quadro antes de a conferencia comecar, e de novo
    /// a cada troca de rede.
    @State private var releasedChain: String?
    /// O "Tentar de novo" da rede que ainda nao respondeu: a conferencia roda outra vez.
    @State private var controlAttempt = 0
    @State private var query = ""
    @State private var backingUp = false
    /// A rede trocada no seletor da tela do endereco, por moeda.
    @State private var chosenNetwork: [String: Asset] = [:]
    /// Moeda da lista completa que o dono quer ver no saldo: abre o Adicionar moeda.
    @State private var adding: AddPick?
    /// A carteira fria: conferir este endereco na tela da Escalibur Cold (galeria D).
    @State private var coldCheck: ColdCheckRoute?
    @State private var path = NavigationPath()
    @State private var openedInitial = false
    /// O endereco ja conferido no toque do Compartilhar: a folha do sistema abre com ele.
    @State private var sharing: SharedAddress?

    struct SharedAddress: Identifiable {
        let id = UUID()
        let text: String
    }

    struct AddPick: Identifiable {
        let id = UUID()
        /// Nil: o "+" do topo, a moeda pelo contrato colado, sem rede escolhida antes.
        let preset: AddCustomTokenView.Preset?
    }

    /// Uma moeda da lista completa, e a rede quando ja escolhida.
    struct CatalogPick: Hashable {
        let coin: CatalogCoin
        let network: CatalogCoin.Network?
    }

    private var wallet: WalletMeta? { session.selectedWallet }
    private var search: CoinSearchStore { .shared }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if wallet?.isObserveOnly == true {
                    observeOnlyRefusal
                } else if let wallet, !wallet.hasBackup, !wallet.isWatchOnly {
                    blocked
                } else if let preselected, let chain = preselected.chain {
                    addressView(asset: preselected, chain: chain)
                } else {
                    chooser
                }
            }
            .background(Palette.body.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: ReceiveCoin.self) { coin in
                coinDestination(coin)
                    .background(Palette.body.ignoresSafeArea())
                    .toolbar(.visible, for: .navigationBar)
                    .navigationBarTitleDisplayMode(.inline)
            }
            .navigationDestination(for: Asset.self) { item in
                if let chain = item.chain {
                    addressView(asset: item, chain: chain)
                        .background(Palette.body.ignoresSafeArea())
                        .toolbar(.visible, for: .navigationBar)
                        .navigationBarTitleDisplayMode(.inline)
                }
            }
            .navigationDestination(for: CoinSearchResult.self) { result in
                catalogLookup(result)
                    .background(Palette.body.ignoresSafeArea())
                    .toolbar(.visible, for: .navigationBar)
                    .navigationBarTitleDisplayMode(.inline)
            }
            .navigationDestination(for: CatalogPick.self) { pick in
                Group {
                    let networks = freshNetworks(pick.coin)
                    if let network = pick.network ?? (networks.count == 1 ? networks.first : nil), let chain = network.chain,
                       let asset = Self.catalogAsset(pick.coin, network) {
                        addressContent(asset: asset, chain: chain, siblings: [], key: pick.coin.id, catalog: (pick.coin, network))
                    } else {
                        catalogNetworkPicker(pick.coin, networks: networks)
                    }
                }
                .background(Palette.body.ignoresSafeArea())
                .toolbar(.visible, for: .navigationBar)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .onAppear(perform: openInitialResult)
        // Gravada a copia com a folha aberta (o "Gravar agora" cobre a folha), a moeda do Mercado abre nas redes dela.
        .onChange(of: wallet?.hasBackup) { openInitialResult() }
        // Trocada para a so de observar com a folha aberta: nada empurrado fica na frente da recusa.
        .onChange(of: wallet?.id) { if wallet?.isObserveOnly == true { path = NavigationPath() } }
        .sheet(item: $adding) { pick in
            NavigationStack { AddCustomTokenView(preset: pick.preset) { adding = nil } }
                .presentationBackground(Palette.void)
        }
        .presentationBackground(Palette.body)
        .presentationCornerRadius(Radius.sheet)
        .fullScreenCover(isPresented: $backingUp) {
            if let wallet { BackupNowFlow(wallet: wallet) { backingUp = false } }
        }
        .fullScreenCover(item: $coldCheck) { route in
            ColdCheckAddressFlow(model: ColdCheckModel(chain: route.chain, address: route.address, wallet: wallet)) { coldCheck = nil }
        }
        // A folha "Remover contrato desta conta" do aviso de delegacao fica aqui, e nao no botao que some com a marca (A5).
        .removeDelegationHost()
    }

    /// A moeda tocada na busca do Mercado, ja na tela das redes, sem animar a entrada. Uma vez so, e nunca com a carteira
    /// ainda sem a copia: a tela de gravar as palavras fica na frente, como em qualquer Receber, e a moeda abre quando a copia
    /// fica pronta (o `onChange` do `hasBackup`). Antes, a marca de aberta vinha antes da copia, e depois de gravar a folha
    /// voltava na lista geral. A so de observar nunca abre (`observeOnlyRefusal`).
    private func openInitialResult() {
        guard let initialResult, !openedInitial, path.isEmpty, wallet?.isObserveOnly != true else { return }
        if let wallet, !wallet.hasBackup, !wallet.isWatchOnly { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { path.append(initialResult) }
        openedInitial = true
    }

    /// A carteira so de observar nao recebe pelo app (pedido do dono, 22/10/2026): as entradas do Receber somem com ela, e esta
    /// tela e a defesa de quem chegar mesmo assim (a busca do Mercado chegava; revisao de 01/12/2026). Sem endereco e sem busca.
    private var observeOnlyRefusal: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            HStack { Spacer(); closeButton }
            Text(ObserveOnlyText.title).typeStyle(.title).foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Text(ObserveOnlyText.scam)
                .typeStyle(.body).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.horizontal, Space.gutter).padding(.top, Space.md)
        .accessibilityIdentifier("receber-so-observar")
    }

    private var blocked: some View {
        VStack(spacing: 0) {
            HStack { Spacer(); closeButton }
            BackupFirstArt(height: 280)
            VStack(spacing: Space.sm) {
                if wallet?.wordsConfirmed == true {
                    Text("Confira a passphrase antes de receber").typeStyle(.title).foregroundStyle(Palette.ink)
                    Text("Você ainda não conferiu a passphrase desta carteira. Se ela estiver anotada errado, o que chegar aqui se perde.")
                        .typeStyle(.body).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Grave a senha da carteira antes de receber").typeStyle(.title).foregroundStyle(Palette.ink)
                    Text("Você ainda não confirmou que anotou as palavras desta carteira. Se o iPhone sumir antes disso, o que chegar aqui se perde.")
                        .typeStyle(.body).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                }
                Label("Leva 2 minutos", systemImage: "clock")
                    .typeStyle(.note).foregroundStyle(Palette.inkMuted)
                    .padding(.top, Space.xxs)
            }
            .multilineTextAlignment(.center)
            .padding(.top, Space.md)
            Spacer(minLength: Space.md)
            PrimaryButton(title: wallet?.wordsConfirmed == true ? String(localized: "Conferir agora") : String(localized: "Gravar agora")) { backingUp = true }
            SecondaryButton(title: String(localized: "Agora não")) { dismiss() }.padding(.top, Space.sm)
        }
        .padding(.horizontal, Space.gutter).padding(.top, Space.md).padding(.bottom, Space.xs)
    }

    // MARK: R1

    private var closeButton: some View {
        Button { dismiss() } label: {
            Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.inkSoft)
                .frame(width: Height.touch, height: Height.touch)
        }
        .accessibilityLabel("Fechar")
    }

    /// R1: so as moedas. A mesma moeda em redes diferentes (USDT na Tron, na Ethereum,
    /// na Solana) e uma linha so; a rede vem depois, quando a moeda estiver escolhida.
    ///
    /// Buscando, aparece qualquer moeda: depois das da carteira e das verificadas, o que
    /// o CoinGecko acha para o texto digitado (`CoinCatalog`). As redes de cada moeda so
    /// sao lidas quando o dono toca nela.
    private var chooser: some View {
        let coins = ReceiveCoin.group(receivable)
        let searching = CoinSearchResults.isSearching(query)
        let filtered = query.isEmpty ? coins : coins.filter { $0.symbol.localizedCaseInsensitiveContains(query) || $0.name.localizedCaseInsensitiveContains(query) }
        let held = Set(Chain.all.compactMap { portfolio.balance($0) }.flatMap(\.holdings).filter { !$0.amount.isZero }.map(\.asset.id))
        let inWallet = filtered.filter { coin in coin.assets.contains { held.contains($0.id) } }
        let others = filtered.filter { coin in !coin.assets.contains { held.contains($0.id) } }
        let listedIDs = Set(coins.compactMap(\.coingeckoID))
        return VStack(alignment: .leading, spacing: 0) {
            // A moeda que nao esta na lista, pelo contrato colado (pedido do dono, 17/10/2026).
            SheetHeader(title: String(localized: "Receber"), close: { dismiss() },
                        extra: ("plus", String(localized: "Adicionar moeda pelo contrato"), "receber-adicionar", { adding = AddPick(preset: nil) }))
            // O teto do texto e a pergunta ao CoinGecko ficam no `coinSearch`, o mesmo do Mercado.
            SearchField(prompt: String(localized: "Buscar qualquer moeda"), text: $query, surface: Palette.rail)
                .padding(.horizontal, Space.gutter).padding(.top, Space.md)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if ContractSearch.isContract(query) {
                        // O contrato colado (pedido do dono, 14/12/2026): a moeda pelo que o aparelho ja sabe, sem rede, nas redes
                        // com conta; sem nada, a linha que abre o Adicionar moeda.
                        ContractMatchRows(query: query, chains: ContractSearch.accountChains(session)) { openContract($0) }
                    } else {
                        if !inWallet.isEmpty {
                            sectionTitle(String(localized: "Na carteira"))
                            ForEach(inWallet) { coinRow($0) }
                        }
                        if !others.isEmpty {
                            if !inWallet.isEmpty || searching { sectionTitle(searching ? String(localized: "Verificadas") : String(localized: "Todas")) }
                            ForEach(others) { coinRow($0) }
                        }
                        if searching {
                            CoinSearchResults(query: query, listedIDs: listedIDs, nothingListed: filtered.isEmpty)
                        }
                    }
                }
                .padding(.top, Space.xs)
                .padding(.bottom, Space.lg)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .coinSearch($query)
        #if DEBUG
        // `-busca <texto>`: a busca ja preenchida, para conferir a lista completa.
        .onAppear {
            if query.isEmpty, let index = DebugDemo.arguments.firstIndex(of: "-busca"), DebugDemo.arguments.indices.contains(index + 1) {
                query = DebugDemo.arguments[index + 1]
            }
        }
        #endif
    }

    /// O toque numa linha do contrato colado: a da lista verificada e a custom abrem o endereco delas; a da lista de dentro do
    /// app abre o endereco dela nessa rede, como a moeda tocada na lista completa (sem rede: a moeda e a rede ja vem da lista de
    /// dentro); a que a carteira tem fora da lista, a usada numa troca e a de buscar na rede abrem o Adicionar moeda com o
    /// contrato, a pre-visualizacao de sempre.
    private func openContract(_ match: ContractLookup.Match) {
        switch match.source {
        case .listed, .custom:
            if let asset = match.asset, receivable.contains(where: { $0.id == asset.id }) { path.append(asset) }
        case .catalog:
            if let chain = match.chain, let list = EmbeddedCatalog.loaded,
               let entry = ContractLookup.catalogEntry(chain: chain, kind: match.kind, list: list) {
                path.append(CatalogPick(coin: entry.coin, network: entry.network))
            }
        case .held, .traded, .unknown:
            adding = AddPick(preset: ContractAddPick(match).preset)
        }
    }

    /// Uma moeda da lista de receber: com uma rede so (a linha nao diz "N redes"), direto para o QR (pedido do dono,
    /// 30/10/2026); senao, a escolha da rede. As redes fora da lista verificada que o CoinGecko e o CoinPaprika conhecem
    /// (o SHIB da BNB, pedido de 17/10/2026) ficam num link embaixo do endereco.
    @ViewBuilder
    private func coinDestination(_ coin: ReceiveCoin) -> some View {
        if coin.assets.count == 1, otherForms(coin).isEmpty, let only = coin.assets.first, let chain = only.chain {
            addressView(asset: only, chain: chain, moreNetworks: coin)
        } else {
            networkPicker(coin)
        }
    }

    /// Tocou numa moeda da busca: le as redes dela e segue para a rede, o endereco ou o
    /// aviso de que ainda nao recebe aqui.
    @ViewBuilder
    private func catalogLookup(_ result: CoinSearchResult) -> some View {
        Group {
            if let coin = search.coins[result.id] {
                let networks = freshNetworks(coin)
                // As redes que a carteira ja recebe pelo mesmo contrato (a custom ja adicionada, ou o token da lista: o USDT0 e o
                // XAUt0 verdadeiros), sempre junto das novas: com uma nova e outra ja adicionada, as duas aparecem (revisao de
                // 02/12/2026; antes, as existentes so entravam sem nenhuma rede nova, e o token da lista caia no "ainda nao recebe").
                let existing = existingNetworks(coin)
                if networks.isEmpty, let verified = Self.verifiedCoin(existing, in: ReceiveCoin.group(receivable)) {
                    // Todas as redes com conta sao contratos da lista: a moeda verificada, como se tocada na lista.
                    coinDestination(verified)
                } else if networks.count == 1, existing.isEmpty, let network = networks.first, let chain = network.chain,
                          let asset = Self.catalogAsset(coin, network) {
                    addressContent(asset: asset, chain: chain, siblings: [], key: coin.id, catalog: (coin, network))
                } else if networks.count + existing.count > 1 {
                    catalogNetworkPicker(coin, networks: networks, existing: existing, image: result.image)
                } else if existing.count == 1, let only = existing.first, let chain = only.chain {
                    addressView(asset: only, chain: chain)
                } else {
                    notReceivable(coin, image: result.image)
                }
            } else if search.coinFailures.contains(result.id) {
                VStack(alignment: .leading, spacing: Space.sm) {
                    Text("Receber \(result.symbol)").typeStyle(.title).foregroundStyle(Palette.ink)
                    Text("O CoinGecko não respondeu agora, e sem ele a carteira não sabe em que rede esta moeda existe.")
                        .typeStyle(.body).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                    SecondaryButton(title: String(localized: "Tentar de novo")) { Task { await search.coin(result.id, symbol: result.symbol, name: result.name) } }
                    Spacer()
                }
                .padding(.horizontal, Space.gutter).padding(.top, Space.xs)
            } else {
                VStack(spacing: Space.md) {
                    Spacer()
                    ProgressView().tint(Palette.inkSoft)
                    Text("Buscando as redes de \(result.symbol)")
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft).multilineTextAlignment(.center)
                        .padding(.horizontal, Space.gutter)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            }
        }
        .task(id: result.id) { await search.coin(result.id, symbol: result.symbol, name: result.name) }
    }

    /// Moeda que so existe em rede que a carteira nao tem (ou desligada): sem endereco.
    /// Mandar para um endereco de outra rede perderia o valor.
    private func notReceivable(_ coin: CatalogCoin, image: URL?) -> some View {
        let accounts = Set(wallet?.accounts.map(\.chainID) ?? [])
        let switchedOff = coin.networks.filter { !accounts.contains($0.chainID) }.compactMap(\.chain)
        return ScrollView {
            VStack(alignment: .leading, spacing: Space.sm) {
                HStack(spacing: Space.sm) {
                    CoinLogo(coingeckoID: coin.id, symbol: coin.symbol, size: 32, remoteURL: image, ringColor: Palette.body)
                    Text("Receber \(coin.symbol)").typeStyle(.title).foregroundStyle(Palette.ink)
                }
                Text(switchedOff.isEmpty
                     ? "A Escalibur ainda não recebe \(coin.symbol): ela existe só em redes que a carteira não tem, ou em que a carteira ainda não mostra token fora da lista. Não envie \(coin.symbol) para nenhum endereço desta carteira."
                     : "\(coin.symbol) existe na \(switchedOff.map(\.name).joined(separator: ", ")), que está desligada nesta carteira. Ligue a rede em Ajustes para receber.")
                    .typeStyle(.body).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, Space.gutter).padding(.top, Space.xs)
        }
    }

    // MARK: Lista completa

    /// A moeda da lista completa como ativo da tela do endereco: token fora da lista, so
    /// para mostrar (o saldo so entra pelo Adicionar moeda, que le a rede). O contrato
    /// passa pela validacao completa da moeda custom; invalido, ou ja na lista, nil.
    static func catalogAsset(_ coin: CatalogCoin, _ network: CatalogCoin.Network) -> Asset? {
        guard let chain = network.chain, case .token(let contract)? = try? CustomToken.kind(chain: chain, address: network.contract) else {
            return nil
        }
        // Achada pelo CoinPaprika (reserva da busca): o id dele nao e id de preco do CoinGecko. A rede achada so pelo
        // nome tambem fica sem id: um clone com o mesmo nome levaria a logo e o preco da moeda (revisao de 23/11/2026).
        // E so com a lista embarcada confirmando o contrato, como no Android: o QR mostra a logo (e a moeda de base de uma
        // forma embrulhada) por esse id (rodada 5 da revisao de seguranca).
        let bare = Asset(chainID: chain.id, kind: .token(contract: contract), symbol: coin.symbol, name: coin.name, decimals: 0,
                         coingeckoID: nil, isStablecoin: false, origin: .discovered)
        guard !coin.id.hasPrefix(CoinCatalog.paprikaPrefix), network.byName != true,
              EmbeddedCatalog.loaded?.confirms(id: coin.id, asset: bare) == true else { return bare }
        return Asset(chainID: chain.id, kind: .token(contract: contract), symbol: coin.symbol, name: coin.name, decimals: 0,
                     coingeckoID: coin.id, isStablecoin: false, origin: .discovered)
    }

    /// As redes da moeda em que esta carteira tem conta e que ainda nao estao nela (pela
    /// lista ou como moeda custom).
    private func freshNetworks(_ coin: CatalogCoin) -> [CatalogCoin.Network] {
        let accounts = Set(wallet?.accounts.map(\.chainID) ?? [])
        let known = Set(receivable.map(\.id))
        return coin.networks.filter { network in
            guard accounts.contains(network.chainID), let asset = Self.catalogAsset(coin, network) else { return false }
            return !known.contains(asset.id)
        }
    }

    /// As redes da moeda que a carteira ja recebe, pelo mesmo contrato na mesma rede: a moeda custom ja adicionada (ou um token
    /// da lista com o mesmo contrato), na forma que esta na carteira. O `freshNetworks` tira essas, e a moeda custom ja
    /// adicionada caia no "ainda nao recebe" (revisao de 01/12/2026).
    private func existingNetworks(_ coin: CatalogCoin) -> [Asset] {
        Self.existingAssets(coin, accounts: Set(wallet?.accounts.map(\.chainID) ?? []), receivable: receivable)
    }

    /// O `existingNetworks` sem a tela, para os testes. O contrato da lista conta como ja na carteira: o `catalogAsset` recusa
    /// ele (o `CustomToken.kind` lanca `.alreadyListed`), e o USDT0 e o XAUt0 verdadeiros da busca caiam no "ainda nao recebe,
    /// nao envie" (revisao de 02/12/2026).
    static func existingAssets(_ coin: CatalogCoin, accounts: Set<String>, receivable: [Asset]) -> [Asset] {
        let known = Dictionary(receivable.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        return coin.networks.compactMap { network in
            guard accounts.contains(network.chainID), let asset = catalogAsset(coin, network) ?? listedAsset(network),
                  let held = known[asset.id], seen.insert(held.id).inserted else { return nil }
            return held
        }
    }

    /// O token da lista com o contrato desta rede da moeda, ou nil (contrato fora da lista, ou invalido).
    static func listedAsset(_ network: CatalogCoin.Network) -> Asset? {
        guard let chain = network.chain else { return nil }
        do {
            _ = try CustomToken.kind(chain: chain, address: network.contract)
            return nil
        } catch CustomToken.Problem.alreadyListed(let listed) {
            return listed
        } catch {
            return nil
        }
    }

    /// Todas as redes ja na carteira sao tokens da lista, de uma moeda so da lista de receber: essa moeda, para abrir como se
    /// tocada na lista (com o selo e as outras redes dela). Com uma custom no meio, ou tokens de moedas diferentes, nil.
    static func verifiedCoin(_ existing: [Asset], in coins: [ReceiveCoin]) -> ReceiveCoin? {
        guard !existing.isEmpty, existing.allSatisfy(\.isVerified) else { return nil }
        let ids = Set(existing.map(\.id))
        return coins.first { coin in ids.isSubset(of: Set(coin.assets.map(\.id))) }
    }

    /// Redes de fora da lista de uma moeda verificada (o PEPE da lista na Ethereum, e o
    /// da BNB Chain que o CoinGecko lista).
    private func extraNetworks(_ coin: ReceiveCoin) -> [CatalogCoin.Network] {
        guard let id = coin.coingeckoID, !coin.isCustom, let entry = search.coins[id] else { return [] }
        return freshNetworks(entry)
    }

    /// As formas embrulhadas da moeda que a carteira recebe (WBTC e cbBTC no BTC; WETH e o
    /// ETH da Binance no ETH). Cada uma e a sua propria moeda no saldo: tocar abre o endereco
    /// dela, e o seletor embaixo do QR passa por todas as formas (`forms(of:)`).
    private func otherForms(_ coin: ReceiveCoin) -> [Asset] {
        guard let id = coin.coingeckoID, coin.assets.contains(where: { $0.kind == .native }) else { return [] }
        return receivable.filter { asset in asset.coingeckoID.flatMap { ReceiveCoin.wrappedForms[$0] } == id }
    }

    private func otherFormRow(_ asset: Asset) -> some View {
        NavigationLink(value: asset) {
            HStack(spacing: Space.sm) {
                if let chain = asset.chain { NetworkBadge(chain: chain, size: 32, ring: Palette.body) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: asset.chain?.name ?? "").typeStyle(.row).foregroundStyle(Palette.ink)
                    Text(verbatim: [asset.chain.map(ReceiveCoin.standard) ?? "", "\(asset.symbol) · \(asset.name)"].filter { !$0.isEmpty }.joined(separator: " · "))
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                }
                Spacer()
                Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
            }
            .frame(minHeight: Height.row)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("outra-forma-\(asset.symbol)-\(asset.chainID)")
    }

    /// A rede de uma moeda fora da lista com mais de uma rede. `existing`: as redes em que a carteira ja recebe a moeda (a custom
    /// ja adicionada, o token da lista), que abrem o endereco da forma que esta na carteira.
    private func catalogNetworkPicker(_ coin: CatalogCoin, networks: [CatalogCoin.Network], existing: [Asset] = [], image: URL? = nil) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Space.sm) {
                    // A moeda pelo id da busca (como no cabecalho da busca), nunca a logo baixada pelo contrato de uma rede.
                    CoinLogo(coingeckoID: coin.id, symbol: coin.symbol, size: 32, remoteURL: image, ringColor: Palette.body)
                    Text("Receber \(coin.symbol)").typeStyle(.title).foregroundStyle(Palette.ink)
                }
                Text("Escolha a rede. Tem de ser a mesma que quem envia escolher: \(coin.symbol) enviado por outra rede não chega a este endereço.")
                    .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.sm)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 0) {
                    ForEach(existing) { asset in existingNetworkRow(asset) }
                    ForEach(networks, id: \.self) { network in catalogNetworkRow(coin, network) }
                }
                .padding(.top, Space.md)
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, Space.xs)
        }
    }

    @ViewBuilder
    private func catalogNetworkRow(_ coin: CatalogCoin, _ network: CatalogCoin.Network) -> some View {
        if let chain = network.chain {
            NavigationLink(value: CatalogPick(coin: coin, network: network)) {
                HStack(spacing: Space.sm) {
                    NetworkBadge(chain: chain, size: 32, ring: Palette.body)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(chain.name).typeStyle(.row).foregroundStyle(Palette.ink)
                        Text("\(ReceiveCoin.standard(chain)) · não verificado").typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    }
                    Spacer()
                    Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                }
                .frame(minHeight: Height.row)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    /// A rede em que a carteira ja recebe a moeda da busca: abre o endereco da forma que esta na carteira, sem o Adicionar.
    @ViewBuilder
    private func existingNetworkRow(_ asset: Asset) -> some View {
        if let chain = asset.chain {
            NavigationLink(value: asset) {
                HStack(spacing: Space.sm) {
                    NetworkBadge(chain: chain, size: 32, ring: Palette.body)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(chain.name).typeStyle(.row).foregroundStyle(Palette.ink)
                        // O token da lista so com o padrao, como no seletor da moeda verificada; a custom diz que ja esta na carteira.
                        (asset.isVerified ? Text(verbatim: ReceiveCoin.standard(chain)) : Text("\(ReceiveCoin.standard(chain)) · já adicionada"))
                            .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                    }
                    Spacer()
                    Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                }
                .frame(minHeight: Height.row)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("receber-rede-existente-\(asset.chainID)")
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).typeStyle(.note).foregroundStyle(Palette.inkSoft)
            .padding(.horizontal, Space.gutter).padding(.top, Space.md).padding(.bottom, Space.xxs)
    }

    private func coinRow(_ coin: ReceiveCoin) -> some View {
        NavigationLink(value: coin) {
            HStack(spacing: Space.sm) {
                CoinLogo(coingeckoID: coin.coingeckoID, symbol: coin.symbol, size: 36, network: coin.isCustom ? coin.assets.first?.chain : nil,
                         ringColor: Palette.body, unverified: coin.isCustom,
                         logoAsset: coin.isCustom ? coin.assets.first : nil)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: coin.symbol).typeStyle(.row).foregroundStyle(Palette.ink)
                        if coin.isCustom { TokenBadge(.custom) }
                    }
                    (coin.isCustom ? Text("\(coin.name) na \(coin.assets.first?.chain?.name ?? "")") : Text(verbatim: coin.name))
                        .typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1)
                }
                Spacer()
                // As versoes em token contam como rede: o BTC recebe na Bitcoin e, como WBTC,
                // cbBTC ou BTCB, nas redes delas (pedido do dono, 16/10/2026).
                let networks = coin.assets.count + otherForms(coin).count
                if networks > 1 {
                    Text("\(networks) redes").typeStyle(.note).foregroundStyle(Palette.inkMuted)
                }
                Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
            }
            .padding(.horizontal, Space.gutter).frame(minHeight: Height.row)
        }
        .buttonStyle(RowStyle(surface: .body))
    }

    /// R1b: a rede. Quem envia escolhe a rede do lado de la; as duas tem de ser a mesma.
    private func networkPicker(_ coin: ReceiveCoin) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Space.sm) {
                    CoinLogo(coingeckoID: coin.coingeckoID, symbol: coin.symbol, size: 32, network: nil, ringColor: Palette.body)
                    Text("Receber \(coin.symbol)").typeStyle(.title).foregroundStyle(Palette.ink)
                }
                Text("Escolha a rede. Tem de ser a mesma que quem envia escolher: \(coin.symbol) enviado por outra rede não chega a este endereço.")
                    .typeStyle(.body).foregroundStyle(Palette.inkSoft).padding(.top, Space.sm)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 0) {
                    ForEach(coin.assets) { asset in
                        if let chain = asset.chain {
                            NavigationLink(value: asset) {
                                HStack(spacing: Space.sm) {
                                    NetworkBadge(chain: chain, size: 32, ring: Palette.body)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(chain.name).typeStyle(.row).foregroundStyle(Palette.ink)
                                        if asset.kind != .native {
                                            Text(ReceiveCoin.standard(chain)).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                                }
                                .frame(minHeight: Height.row)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    // As versoes em token entram na mesma lista, como mais uma rede: quem
                    // quer receber SOL pela BEP-20 escolhe a BNB Chain aqui (pedido do dono,
                    // 15/10/2026). A linha diz qual token e.
                    ForEach(otherForms(coin)) { asset in otherFormRow(asset) }
                }
                .padding(.top, Space.md)
                if !otherForms(coin).isEmpty {
                    Text("As redes com o nome de um token recebem a versão de \(coin.symbol) emitida naquela rede, que vale o mesmo enquanto o emissor mantiver o lastro. Quem envia tem de escolher exatamente a mesma rede.")
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true).padding(.top, Space.sm)
                }
                let extras = extraNetworks(coin)
                if !extras.isEmpty, let id = coin.coingeckoID, let entry = search.coins[id] {
                    Text("Fora da lista verificada").typeStyle(.note).foregroundStyle(Palette.inkSoft).padding(.top, Space.lg)
                    Text("O CoinGecko e o CoinPaprika listam \(coin.symbol) também nestas redes, com o contrato de cada uma. A Escalibur ainda não conferiu esses contratos.")
                        .typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true).padding(.top, 2)
                    VStack(spacing: 0) {
                        ForEach(extras, id: \.self) { network in catalogNetworkRow(entry, network) }
                    }
                    .padding(.top, Space.xs)
                }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, Space.xs)
        }
        .task(id: coin.id) { if let id = coin.coingeckoID, !coin.isCustom { await search.coin(id, symbol: coin.symbol, name: coin.name) } }
    }

    /// Tudo o que a carteira recebe: nativas e tokens da lista nas redes com conta, e as
    /// moedas custom (cada uma na sua linha, nunca junto de um ativo da lista).
    private var receivable: [Asset] {
        let accounts = Set(wallet?.accounts.map(\.chainID) ?? [])
        let custom = session.metadata.customTokens.filter { accounts.contains($0.chainID) }
        return Chain.all.filter { accounts.contains($0.id) }.flatMap { TokenRegistry.assets(on: $0) } + custom
    }

    // MARK: R2

    /// A tela do endereco, com a rede que o seletor escolheu (a da lista, de inicio).
    @ViewBuilder
    private func addressView(asset: Asset, chain: Chain, moreNetworks: ReceiveCoin? = nil) -> some View {
        let siblings = forms(of: asset)
        // A escolha vale para a moeda por onde se entrou: voltar e tocar noutra rede abre
        // a rede tocada, e nao a escolhida antes no seletor.
        let key = asset.id
        let shown = chosenNetwork[key].flatMap { choice in siblings.first { $0.id == choice.id } } ?? asset
        let network = shown.chain ?? chain
        addressContent(asset: shown, chain: network, siblings: siblings, key: key, moreNetworks: moreNetworks)
    }

    /// Todo caminho ate um endereco passa por aqui: a lista, a busca e as outras redes. A conta
    /// da Tron com outra chave no controle nao aparece por nenhum (auditoria de 31/10/2026).
    @ViewBuilder
    private func addressContent(asset: Asset, chain: Chain, siblings: [Asset], key: String,
                                catalog: (coin: CatalogCoin, network: CatalogCoin.Network)? = nil,
                                moreNetworks: ReceiveCoin? = nil) -> some View {
        Group {
            // A recusa leva o mesmo seletor de rede do endereco: o dono troca para outra rede da moeda sem voltar (09/12/2026). A rede
            // recusada continua sem endereco, sem copiar e sem QR; a escolhida passa por estas mesmas conferencias.
            let switcher = (asset: asset, siblings: siblings, key: key)
            if let mark = wallet?.foreignControl(on: chain) {
                foreignBlocked(mark, chain: chain, switcher: switcher)
            } else if wallet.map({ !$0.receives(on: chain) }) == true {
                tronForeignBlocked(chain: chain, switcher: switcher)
            } else if let wallet, let owner = session.markedElsewhere(wallet, on: chain) {
                // O mesmo endereco em outra carteira deste aparelho, com a marca: a so de observacao dele tambem nao mostra
                // (pedido do dono, 15/11/2026, a forma mais segura).
                if let mark = owner.foreignControl(on: chain) {
                    foreignBlocked(mark, chain: chain, owner: owner, switcher: switcher)
                } else {
                    tronForeignBlocked(owner: owner, chain: chain, switcher: switcher)
                }
            } else if let wallet, !wallet.showsReceiveAddress(on: chain, waited: releasedChain == releaseKey(chain),
                                                              chainOff: session.metadata.settings.disabledChainIDs.contains(chain.id)) {
                // A quente mostra ja a rede ja lida, e a ainda nao lida depois da espera, mesmo sem resposta da rede, com o aviso;
                // a fria so mostra a rede lida (decisao do dono, 29/11/2026, no lugar da de 15/11/2026).
                checkingControl(waited: releasedChain == releaseKey(chain), chain: chain)
            } else {
                addressBody(asset: asset, chain: chain, siblings: siblings, key: key, catalog: catalog, moreNetworks: moreNetworks,
                            unchecked: wallet?.signs == true && wallet?.controlChecked(on: chain) == false)
            }
        }
        // A hora do deposito: a rede desta conta conferida de novo ao abrir, sem esperar a do destravar (auditoria 8,
        // 14/11/2026). A marca que entra ou sai muda a tela sozinha. A rede ainda nao lida espera ate 3 s pela resposta, para o
        // endereco nao ser copiado antes de uma marca nova chegar (rodada 2). Sem resposta, a conferencia repete enquanto a tela
        // estiver aberta: a marca que chegar fecha o Receber, e a rede lida tira o aviso da quente e abre o endereco da fria, que
        // antes esperava o "Tentar de novo" (decisao do dono, 29/11/2026).
        .task(id: "\(releaseKey(chain))#\(controlAttempt)") {
            guard let id = wallet?.id, wallet?.signs == true else { return }
            let key = releaseKey(chain)
            let release = Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                releasedChain = key
            }
            // Trocada a rede (ou fechada a tela), a liberacao desta nao vale mais.
            let applied = await withTaskCancellationHandler { await controlCheck(id, chain: chain).value } onCancel: { release.cancel() }
            guard !Task.isCancelled else {
                release.cancel()
                return
            }
            if applied {
                release.cancel()
                releasedChain = key
            } else {
                // A conferencia cancelada (a pausa) nao libera na hora: o endereco espera os 3 s (rodada 4 da auditoria 8). A tela
                // trocada (a chave nova) ou coberta nessa espera cancela a liberacao velha, que gravaria por cima da nova (rodada 11).
                await withTaskCancellationHandler { await release.value } onCancel: { release.cancel() }
                guard !Task.isCancelled else { return }
            }
            while !Task.isCancelled, let current = wallet, current.id == id, current.receives(on: chain), !current.controlChecked(on: chain),
                  !session.metadata.settings.disabledChainIDs.contains(chain.id) {
                try? await Task.sleep(for: AppSession.unreadRetry)
                guard !Task.isCancelled, releaseKey(chain) == key else { return }
                _ = await controlCheck(id, chain: chain).value
            }
        }
    }

    /// A conferencia desta rede para o Receber. Na Tron, a dela (cancelada, nil: o endereco espera os 3 s, como nas outras redes;
    /// rodada 4 da auditoria 8). Numa EVM, tambem as outras EVM marcadas: a marca de uma fecha todas, e so ela sendo conferida a tira.
    private func controlCheck(_ id: UUID, chain: Chain) -> Task<Bool, Never> {
        if chain.family == .tron {
            let tron = session.checkTronControl(id)
            return Task { await tron.value != nil }
        }
        let marked = chain.family == .evm
            ? Set((wallet?.foreignControl ?? [:]).keys.filter { Chain.find($0)?.family == .evm }) : []
        return session.checkForeignControl(id, chains: marked.union([chain.id]))
    }

    /// A rede e o endereco que a conta tem agora: a troca da TON para a W5 com a tela aberta volta a esperar a conferencia, como na
    /// abertura, e a W5 nao aparece antes da marca dela chegar (rodada 10 da auditoria 8).
    private func releaseKey(_ chain: Chain) -> String {
        "\(chain.id)|\(wallet?.account(chain)?.address ?? "")"
    }

    /// Enquanto a conferencia da abertura nao volta. `waited`: passaram os 3 s e a rede desta conta ainda nao foi lida.
    private func checkingControl(waited: Bool, chain: Chain) -> some View {
        VStack(spacing: Space.sm) {
            if preselected != nil { HStack { Spacer(); closeButton } }
            Spacer()
            ProgressView().tint(Palette.inkSoft)
            Text("Conferindo esta conta na rede").typeStyle(.body).foregroundStyle(Palette.inkSoft)
            if session.metadata.settings.disabledChainIDs.contains(chain.id) {
                // A rede desligada nao e consultada: a conferencia nunca chegaria, e o "Tentar de novo" nao faria nada.
                Text("Ligue a rede \(chain.name) nos Ajustes para o app conferir de novo.")
                    .typeStyle(.body).foregroundStyle(Palette.inkSoft).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            } else if waited {
                Text("A rede ainda não respondeu. O endereço aparece depois que esta conta for conferida.")
                    .typeStyle(.body).foregroundStyle(Palette.inkSoft).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if ReceiveText.clockDoubted(chain) {
                    // A fria espera a conferencia: com a leitura recusada pelo relogio, o motivo (lote 2, F2).
                    Text(verbatim: XRPLReader.clockText)
                        .typeStyle(.body).foregroundStyle(Palette.caution).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                SecondaryButton(title: String(localized: "Tentar de novo")) {
                    releasedChain = nil
                    controlAttempt += 1
                }
                .padding(.top, Space.xs)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Space.gutter).padding(.top, Space.md)
        .accessibilityIdentifier("receber-conferindo")
    }

    /// Outra chave, conta ou contrato no controle desta conta nesta rede (auditoria 8, 14/11/2026): o endereco nao aparece,
    /// como na Tron. O aviso diz o que foi visto e o que fazer.
    /// `owner`: a outra carteira deste aparelho com o mesmo endereco, onde a marca foi vista.
    /// `switcher`: a moeda, as formas dela e a chave da escolha, para o seletor de rede (`receber-rede`) embaixo do aviso.
    private func foreignBlocked(_ mark: ForeignControl, chain: Chain, owner: WalletMeta? = nil,
                                switcher: (asset: Asset, siblings: [Asset], key: String)) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            if preselected != nil { HStack { Spacer(); closeButton } }
            Text(chain.name).typeStyle(.title).foregroundStyle(Palette.ink)
            Text(mark.message).typeStyle(.body).foregroundStyle(Palette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
            if let owner { markedElsewhereNote(owner) }
            // A marca de outra rede EVM: o dono fica sabendo onde tirar a delegacao (rodada 3 da auditoria 8).
            if let origin = (owner ?? wallet)?.foreignControlOrigin(on: chain), origin != chain {
                Text("Vista na rede \(origin.name). O endereço e a chave são os mesmos em todas as redes EVM.").typeStyle(.body).foregroundStyle(Palette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
                // A rede desligada nao e consultada, e a marca dela nunca sairia (rodada 4 da auditoria 8).
                if session.metadata.settings.disabledChainIDs.contains(origin.id) {
                    Text("Ligue a rede \(origin.name) nos Ajustes para o app conferir de novo.").typeStyle(.body).foregroundStyle(Palette.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("Por isso o app não mostra este endereço.").typeStyle(.body).foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            // Tirar o contrato, na rede em que ele foi visto (pedido do dono, 08/12/2026).
            if let holder = owner ?? wallet {
                RemoveDelegationButton(wallet: holder, chain: holder.foreignControlOrigin(on: chain) ?? chain).padding(.top, Space.xs)
            }
            addressNetworkMenu(asset: switcher.asset, chain: chain, siblings: switcher.siblings, key: switcher.key).padding(.top, Space.md)
            Spacer()
        }
        .padding(.horizontal, Space.gutter).padding(.top, Space.md)
        .accessibilityIdentifier("receber-outra-chave")
    }

    private func markedElsewhereNote(_ owner: WalletMeta) -> some View {
        Text("Este endereço também está na carteira \(owner.name), e lá a rede mostrou outra chave no controle.")
            .typeStyle(.body).foregroundStyle(Palette.inkSoft)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// A conta da Tron desta carteira tem outra chave no controle, visto na importacao ou ao abrir com passphrase
    /// (revisao da auditoria 4, C7-05; 08/11/2026): o endereco nao aparece.
    private func tronForeignBlocked(owner: WalletMeta? = nil, chain: Chain, switcher: (asset: Asset, siblings: [Asset], key: String)) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            if preselected != nil { HStack { Spacer(); closeButton } }
            Text("Esta conta na Tron é controlada por outra chave").typeStyle(.title).foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Text("Quando esta carteira abriu neste aparelho, a rede mostrou outra chave no controle da conta na Tron. É o golpe da frase com saldo: o que entrar nela, quem controla essa chave leva. Por isso o app não mostra este endereço.")
                .typeStyle(.body).foregroundStyle(Palette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
            if let owner { markedElsewhereNote(owner) }
            addressNetworkMenu(asset: switcher.asset, chain: chain, siblings: switcher.siblings, key: switcher.key).padding(.top, Space.md)
            Spacer()
        }
        .padding(.horizontal, Space.gutter).padding(.top, Space.md)
        .accessibilityIdentifier("receber-tron-outra-chave")
    }

    /// Todas as formas da moeda que a carteira recebe: a nativa e o token nas outras redes
    /// (USDT na Tron e na Ethereum), e as versoes embrulhadas (WBTC e cbBTC no BTC). Do
    /// WBTC tambem se chega ao BTC e as outras formas: e a mesma moeda para quem recebe
    /// (pedido do dono, 16/10/2026). Cada endereco ainda so recebe o que a rede dele aceita.
    private func forms(of asset: Asset) -> [Asset] {
        let coins = ReceiveCoin.group(receivable)
        guard let own = coins.first(where: { coin in coin.assets.contains { $0.id == asset.id } }) else { return [asset] }
        let base = asset.coingeckoID.flatMap { ReceiveCoin.wrappedForms[$0] }.flatMap { id in coins.first { $0.coingeckoID == id } } ?? own
        let all = base.assets + otherForms(base)
        return all.contains { $0.id == asset.id } ? all : own.assets
    }

    /// A moeda que a forma representa, para o logo no meio do QR: o BTC no WBTC da Ethereum,
    /// com a rede no selo embaixo.
    private func baseCoin(_ asset: Asset) -> (id: String?, symbol: String) {
        guard let wrapped = asset.coingeckoID, let id = ReceiveCoin.wrappedForms[wrapped],
              let coin = ReceiveCoin.group(receivable).first(where: { $0.coingeckoID == id }) else {
            return (asset.coingeckoID, asset.symbol)
        }
        return (id, coin.symbol)
    }

    /// Com mais de uma rede, a rede embaixo do QR, com o logo de cada rede na lista, porque
    /// escolher rede e reconhecer o logo (pedido do dono, 14/10/2026). A linha de um token
    /// diz qual e: na Ethereum, o BTC chega como WBTC ou como cbBTC.
    @ViewBuilder
    private func addressNetworkMenu(asset: Asset, chain: Chain, siblings: [Asset], key: String) -> some View {
        if siblings.count > 1 {
            ReceiveFormMenu(forms: siblings, selected: asset) { item in
                withAnimation(Motion.fade) { chosenNetwork[key] = item }
            }
            .accessibilityIdentifier("receber-rede")
            .frame(maxWidth: .infinity)
        }
    }

    /// `catalog`: moeda achada na busca, fora da lista verificada. A tela mostra o
    /// contrato que quem envia tem de usar e oferece adicionar a moeda ao saldo.
    /// `moreNetworks`: a moeda de uma rede so que abriu direto no QR; as redes dela fora da
    /// lista verificada aparecem num link no fim.
    private func addressBody(asset: Asset, chain: Chain, siblings: [Asset], key: String,
                             catalog: (coin: CatalogCoin, network: CatalogCoin.Network)?,
                             moreNetworks: ReceiveCoin?, unchecked: Bool) -> some View {
        let address = wallet?.account(chain)?.address ?? ""
        let balance = portfolio.balance(chain)
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if preselected != nil {
                    // Aberta direto, sem barra de navegacao: o fechar no topo.
                    HStack(spacing: Space.xs) {
                        Spacer()
                        closeButton
                    }
                }
                // A rede e o token ao lado do titulo (pedido do dono, 17/10/2026); sem espaco
                // (nome longo, texto grande), embaixo, como antes.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: Space.md) {
                        receiveTitle(asset)
                        Spacer(minLength: 0)
                        receiveSubtitle(asset: asset, chain: chain, alignment: .trailing)
                    }
                    VStack(alignment: .leading, spacing: Space.xs) {
                        receiveTitle(asset)
                        receiveSubtitle(asset: asset, chain: chain, alignment: .leading)
                    }
                }

                if wallet?.isCold == true {
                    // A fria: o cartao "Conferir no aparelho" fica embaixo do endereco (galeria D).
                } else if wallet?.isWatchOnly == true {
                    // Golpe comum: alguem pede para "observar" o endereco dele e depositar ali.
                    // O app nao tem a chave deste endereco (auditoria 3, B3).
                    Banner(kind: .caution, title: String(localized: "Carteira só de observação"),
                           message: String(localized: "Este app não tem a chave deste endereço: o que chegar aqui não sai por este app. Se alguém pediu para você observar um endereço e depositar nele, é golpe."))
                        .padding(.top, Space.md)
                        .accessibilityIdentifier("receber-observacao")
                }
                qrPlate(address: address, chain: chain, asset: asset).padding(.top, Space.lg)
                addressNetworkMenu(asset: asset, chain: chain, siblings: siblings, key: key).padding(.top, Space.md)

                AddressBlocks(address: address).padding(.top, Space.base)
                if unchecked {
                    // A quente sem a resposta da rede: o endereco aparece, e a conferencia segue repetindo com a tela aberta
                    // (decisao do dono, 29/11/2026).
                    Text(ReceiveText.unchecked(on: chain))
                        .typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                        .padding(.top, Space.sm)
                        .accessibilityIdentifier("receber-nao-conferida")
                }

                warning(chain: chain, asset: asset, exists: balance?.accountExists ?? true)
                    .padding(.top, Space.md)
                if wallet?.isCold == true, !address.isEmpty {
                    ColdCheckAddressCard { coldCheck = ColdCheckRoute(chain: chain, address: address) }.padding(.top, Space.md)
                }
                if let catalog {
                    catalogBlock(asset: asset, chain: chain, coin: catalog.coin, network: catalog.network).padding(.top, Space.sm)
                }
                if catalog == nil, asset.kind != .native, let reference = CustomToken.reference(asset.kind) {
                    // Todo token: quem envia tem de mandar este contrato, nao outro com o mesmo
                    // simbolo. O copiar fica no proprio cartao; o botao do topo saiu (pedido do
                    // dono, 17/10/2026).
                    contractCard(reference, badge: asset.isCustom ? .custom : nil, chain: chain,
                                 title: Self.contractTitle(asset.symbol, chain: chain))
                        .padding(.top, Space.sm)
                }
                if case .issued = asset.kind, asset.isCustom, balance?.holdings.contains(where: { $0.asset.id == asset.id }) != true {
                    Text("Para receber \(asset.symbol), esta conta precisa antes de uma linha de confiança com o emissor. A Escalibur ainda não abre linha de confiança para moeda custom: sem ela, o envio de quem manda não passa e o valor fica com quem enviou.")
                        .typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                        .padding(.top, Space.sm)
                } else if case .issued = asset.kind, balance?.holdings.contains(where: { $0.asset.id == asset.id }) != true {
                    // Token emitido (XRP Ledger, Stellar): sem linha de confianca, o envio
                    // de quem manda nao passa e volta; nada se perde, mas nao chega.
                    Text("Para receber \(asset.symbol), esta conta precisa antes de uma linha de confiança com o emissor do \(asset.symbol). Sem ela, o envio de quem manda não passa e o valor fica com quem enviou. A linha é criada na primeira troca por \(asset.symbol) aqui na carteira.")
                        .typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
                        .padding(.top, Space.sm)
                }

                CopyButton {
                    // Conferido na carteira gravada, na hora do toque, e o visto so no ok (rodada 10 da auditoria 8), como o Android.
                    guard let id = session.selectedWallet?.id, session.copyableAddress(id, chains: [chain], waited: releasedChain == releaseKey(chain)) == address
                    else { return false }
                    Pasteboard.copyReceiveAddress(address, hasPassphrase: session.selectedWallet?.silentWallet, session: session)
                    toasts.show(String(localized: "Endereço copiado. Depois de colar, confira o endereço inteiro, inclusive o meio."))
                    return true
                }
                .padding(.top, Space.lg)
                // O Compartilhar do sistema tem o Copiar, sem prazo e sem o localOnly: some quando o
                // endereco nao pode ir para o Mac (carteira com passphrase, Super Security), como a copia
                // (segunda passada da auditoria de 03/11/2026).
                if Pasteboard.macAllowed(session, hasPassphrase: session.selectedWallet?.silentWallet) {
                    // Um botao, e nao o ShareLink: o endereco e conferido de novo na carteira gravada na hora do toque, como o
                    // Copiar acima e os dois botoes do Android (pentest de 07/12/2026). O ShareLink abria a folha com o endereco de
                    // quando a tela foi desenhada, sem passar pela conferencia.
                    Button {
                        guard let id = session.selectedWallet?.id,
                              session.copyableAddress(id, chains: [chain], waited: releasedChain == releaseKey(chain)) == address else { return }
                        sharing = SharedAddress(text: address)
                    } label: {
                        Text("Compartilhar").typeStyle(.action).frame(maxWidth: .infinity).frame(height: Height.secondary)
                    }
                    .buttonStyle(SecondaryStyle())
                    .padding(.top, Space.sm)
                    .accessibilityIdentifier("receber-compartilhar")
                    .sheet(item: $sharing) { shared in
                        AddressShareSheet(text: shared.text).presentationDetents([.medium, .large]).ignoresSafeArea()
                    }
                }
                if let coin = moreNetworks { moreNetworksLink(coin).padding(.top, Space.sm) }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, Space.xs)
            .padding(.bottom, Space.lg)
        }
        .sensoryFeedback(.impact(weight: .light), trigger: toasts.current?.id)
        .task(id: moreNetworks?.id) {
            if let coin = moreNetworks, let id = coin.coingeckoID, !coin.isCustom { await search.coin(id, symbol: coin.symbol, name: coin.name) }
        }
    }

    /// As redes fora da lista verificada da moeda que abriu direto no QR, quando a lista
    /// embarcada ou a leitura na rede conhece alguma.
    @ViewBuilder
    private func moreNetworksLink(_ coin: ReceiveCoin) -> some View {
        if !extraNetworks(coin).isEmpty, let id = coin.coingeckoID, let entry = search.coins[id] {
            NavigationLink(value: CatalogPick(coin: entry, network: nil)) {
                Text("\(coin.symbol) em outras redes, fora da lista verificada")
                    .typeStyle(.body)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: Height.touch)
                    .contentShape(Rectangle())
            }
            .buttonStyle(TertiaryStyle())
        }
    }

    private func receiveTitle(_ asset: Asset) -> some View {
        Text("Receber \(asset.symbol)").typeStyle(.title).foregroundStyle(Palette.ink).lineLimit(1).fixedSize()
    }

    /// "pela rede X" e, no token, qual e pelo nome da lista: "XRP" sozinho nao diz que e o
    /// da Binance.
    private func receiveSubtitle(asset: Asset, chain: Chain, alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            Text("pela rede \(chain.name)").typeStyle(.body).foregroundStyle(Palette.inkSoft).lineLimit(1)
            if asset.kind != .native {
                Text(verbatim: "\(asset.name) · \(ReceiveCoin.standard(chain))").typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1)
            }
        }
        .multilineTextAlignment(alignment == .trailing ? .trailing : .leading)
        .fixedSize()
    }

    /// O contrato da lista completa e o caminho para a moeda aparecer no saldo.
    private func catalogBlock(asset: Asset, chain: Chain, coin: CatalogCoin, network: CatalogCoin.Network) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            if coin.hasNotice {
                // O texto do aviso e de quem escreveu, com link: a tela so diz que existe.
                Text("O CoinGecko publicou um aviso sobre \(coin.symbol) (ataque, migração ou golpe). Confira as notícias da moeda antes de receber.")
                    .typeStyle(.note).foregroundStyle(Palette.caution).fixedSize(horizontal: false, vertical: true)
            }
            contractCard(CustomToken.reference(asset.kind) ?? network.contract, badge: .unverified, chain: chain,
                         title: Self.contractTitle(asset.symbol, chain: chain))
            Text("Contrato listado pelo CoinGecko ou pelo CoinPaprika, fora da lista verificada da Escalibur. Para o saldo aparecer na carteira, adicione a moeda: a carteira lê nome, símbolo e casas na própria rede antes de salvar.")
                .typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
            // Ja adicionada, o botao sai (pedido do dono, 17/10/2026).
            if !alreadyAdded(asset, chain: chain) {
                SecondaryButton(title: String(localized: "Adicionar \(asset.symbol) à carteira")) {
                    adding = AddPick(preset: AddCustomTokenView.Preset(chain: chain, kind: asset.kind))
                }
                .padding(.top, Space.xxs)
            }
        }
    }

    /// A moeda ja esta entre as custom desta carteira: o mesmo contrato na mesma rede (na EVM,
    /// sem olhar a caixa).
    private func alreadyAdded(_ asset: Asset, chain: Chain) -> Bool {
        guard let reference = CustomToken.reference(asset.kind) else { return false }
        return session.metadata.customTokens.contains { token in
            guard token.chainID == chain.id, let saved = CustomToken.reference(token.kind) else { return false }
            return chain.family == .evm ? saved.lowercased() == reference.lowercased() : saved == reference
        }
    }

    /// Diz que e o contrato da moeda, e nao o endereco de deposito (pedido do dono, 18/10/2026),
    /// sem o "quem envia tem de usar este" (pedido do dono, 18/10/2026).
    static func contractTitle(_ symbol: String, chain: Chain) -> String {
        CustomToken.usesIssuer(chain)
            ? String(localized: "Emissor da moeda \(symbol)")
            : String(localized: "Contrato da moeda \(symbol)")
    }

    /// O contrato do token, num desenho que nao se confunde com o endereco de deposito: letra
    /// menor, num cartao liso, e o copiar so pelo icone na ponta (pedidos do dono, 17/10/2026).
    private func contractCard(_ contract: String, badge: TokenBadge.Kind?, chain: Chain, title: String) -> some View {
        HStack(alignment: .center, spacing: Space.sm) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    if let badge { TokenBadge(badge) }
                    Text(title).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                }
                Text(verbatim: contract)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(Palette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("receber-contrato")
            Spacer(minLength: 0)
            Button {
                Pasteboard.copyAddress(contract)
                toasts.show(CustomToken.usesIssuer(chain) ? String(localized: "Emissor do token copiado.") : String(localized: "Contrato do token copiado."))
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(Palette.control))
                    .frame(width: Height.touch, height: Height.touch)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(CustomToken.usesIssuer(chain) ? String(localized: "Copiar o emissor do token") : String(localized: "Copiar o contrato do token"))
            .accessibilityIdentifier("receber-copiar-contrato")
        }
        .padding(.leading, Space.md).padding(.trailing, Space.xs).padding(.vertical, Space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
    }

    /// No meio do QR, o logo da moeda e, no selo embaixo, a rede: o BTC com a Ethereum no
    /// WBTC, o USDT com a Tron (pedido do dono, 16/10/2026). Na rede da propria moeda, so o logo.
    private func qrPlate(address: String, chain: Chain, asset: Asset) -> some View {
        let coin = baseCoin(asset)
        return ZStack {
            if let image = QRCode.image(address, size: 232, scale: displayScale) {
                Image(uiImage: image).interpolation(.none).resizable().frame(width: 232, height: 232)
            }
            CoinLogo(coingeckoID: coin.id, symbol: coin.symbol, size: 48, network: chain, ringColor: Palette.live,
                     unverified: asset.origin != nil && coin.id == asset.coingeckoID,
                     logoAsset: asset.origin != nil ? asset : nil)
                .padding(5)
                .background(Circle().fill(Palette.live))
        }
        .frame(width: 280, height: 280)
        .background(LacquerPlate(cut: 24, radius: Radius.button).fill(Palette.live))
        .frame(maxWidth: .infinity)
        .accessibilityLabel("QR do endereço")
    }

    @ViewBuilder
    private func warning(chain: Chain, asset: Asset, exists: Bool) -> some View {
        let text: String = {
            switch chain.family {
            case .evm:
                // Forma embrulhada (XRP da Binance, WBTC): o mesmo token em outra rede EVM e
                // outro contrato, e chega como token fora da lista (revisao de seguranca, M2).
                if let origin = asset.coingeckoID.flatMap({ ReceiveCoin.wrappedForms[$0] }),
                   let home = Chain.all.first(where: { $0.coingeckoID == origin }) {
                    return String(localized: "Envie só pela rede \(chain.name) (\(ReceiveCoin.standard(chain))). Não é \(home.nativeSymbol) da rede \(home.name): por outra rede, não chega como este token.")
                }
                return String(localized: "Na exchange, escolha a rede \(chain.name). Se vier por outra rede EVM, o saldo aparece naquela rede, desde que ela esteja ligada em Ajustes.")
            case .utxo:
                return String(localized: "Envie só \(chain.nativeName), pela rede \(chain.name). Outra moeda enviada para este endereço se perde.")
            case .xrpl:
                return exists
                    ? String(localized: "Não precisa de tag de destino. Se a exchange pedir, marque que o endereço não tem tag.")
                    : String(localized: "Esta conta ainda não existe no XRP Ledger. O primeiro recebimento precisa ser de 1 XRP ou mais, e 1 XRP fica reservado pela rede.")
            case .stellar:
                return exists
                    ? String(localized: "Não precisa de memo. Se a exchange pedir, marque que o endereço não tem memo.")
                    : String(localized: "Esta conta ainda não existe na Stellar. O primeiro recebimento precisa ser de 1 XLM ou mais, e parte fica reservada pela rede.")
            case .solana:
                return String(localized: "Envie só pela rede Solana. Tokens de outras redes enviados para este endereço se perdem.")
            case .tron:
                return exists
                    ? String(localized: "Envie só pela rede Tron (TRC-20). USDT de outra rede enviado para este endereço se perde.")
                    : String(localized: "Esta conta Tron ainda não está ativa. Ela ativa no primeiro recebimento de TRX ou de token.")
            case .ton:
                return String(localized: "Envie só pela rede TON. Não precisa de comentário.")
            case .sui:
                return String(localized: "Na exchange, escolha a rede Sui. O endereço tem o mesmo formato dos endereços Aptos, e um envio pela Aptos não chega aqui.")
            case .cardano:
                return String(localized: "Na exchange, escolha a rede Cardano. Envie só ADA: tokens nativos que chegarem aqui ainda não podem ser movidos pela Escalibur.")
            case .polkadot:
                return exists
                    ? String(localized: "Na exchange, escolha a rede Polkadot Asset Hub e envie só DOT. DOT enviado pela relay chain antiga não aparece aqui.")
                    : String(localized: "Na exchange, escolha a rede Polkadot Asset Hub. O primeiro recebimento precisa ser de 0,01 DOT ou mais, o mínimo da rede para a conta existir.")
            case .near:
                return exists
                    ? String(localized: "Na exchange, escolha a rede NEAR e envie só NEAR. Esta é a conta implícita da carteira, com 64 caracteres, e não precisa de memo.")
                    : String(localized: "Na exchange, escolha a rede NEAR. Esta é a conta implícita da carteira: ela passa a existir no primeiro recebimento, de qualquer valor, e não precisa de memo.")
            case .aptos:
                return String(localized: "Na exchange, escolha a rede Aptos e envie só APT. O endereço tem o mesmo formato dos endereços Sui, e um envio pela Sui não chega aqui. A conta passa a existir no primeiro recebimento, de qualquer valor.")
            }
        }()
        Text(text).typeStyle(.note).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
    }
}

/// Endereco inteiro em mono, em blocos de 4, com as pontas em destaque: e o que a
/// pessoa confere.
struct AddressBlocks: View {
    let address: String
    var onPlate: Bool = false

    /// Os primeiros caracteres destacados: 4, mais o prefixo fixo da rede quando ele
    /// existe ("0x" na EVM, "bc1q" no bech32), que sozinho nao diferencia endereco.
    static func headLength(_ address: String) -> Int {
        if address.hasPrefix("0x") || address.hasPrefix("0X") { return 6 }
        if let separator = address.firstIndex(of: "1") {
            let hrp = address[..<separator]
            if (2...4).contains(hrp.count), hrp.allSatisfy({ $0.isLowercase }) { return hrp.count + 2 + 4 }
        }
        return 4
    }

    /// Primeiro bloco com o comeco destacado, o meio em blocos de 4, e o ultimo bloco com
    /// os 4 finais destacados: e o que se confere contra a origem num relance.
    static func blocks(_ address: String) -> (blocks: [String], highlighted: Set<Int>) {
        let chars = Array(address)
        let head = min(headLength(address), chars.count)
        let tail = min(4, max(chars.count - head, 0))
        guard chars.count > head + tail else { return ([address], [0]) }
        let middle = Array(chars[head..<(chars.count - tail)])
        var blocks = [String(chars[0..<head])]
        blocks += stride(from: 0, to: middle.count, by: 4).map { String(middle[$0..<min($0 + 4, middle.count)]) }
        blocks.append(String(chars[(chars.count - tail)...]))
        return (blocks, [0, blocks.count - 1])
    }

    var body: some View {
        let (blocks, highlighted) = Self.blocks(address)
        let soft = onPlate ? Palette.plateMuted : Palette.inkSoft
        return FlowText(blocks: blocks) { index, block in
            if highlighted.contains(index) {
                // Marca-texto: letra escura no amarelo, na placa clara e no fundo escuro.
                var text = AttributedString(block)
                text.backgroundColor = Palette.highlight
                text.foregroundColor = Palette.onHighlight
                return Text(text).font(TypeStyle.mono.font).fontWeight(.bold)
            }
            return Text(verbatim: block).font(TypeStyle.mono.font).foregroundColor(soft)
        }
        .textSelection(.disabled)
        .accessibilityLabel(address)
    }
}

/// Blocos de texto em linhas que quebram, com espaco visual entre eles (a copia
/// continua sem espacos).
struct FlowText: View {
    let blocks: [String]
    let content: (Int, String) -> Text

    var body: some View {
        var text = Text("")
        for (index, block) in blocks.enumerated() {
            text = text + content(index, block) + Text(verbatim: index < blocks.count - 1 ? "  " : "").font(.system(size: 8))
        }
        return text.lineSpacing(6).fixedSize(horizontal: false, vertical: true)
    }
}

/// O seletor de rede embaixo do QR, por forma da moeda: a rede, e o token quando nao e
/// a moeda nativa da rede ("Ethereum · WBTC").
struct ReceiveFormMenu: View {
    let forms: [Asset]
    let selected: Asset
    let onSelect: (Asset) -> Void
    @State private var open = false

    private func title(_ asset: Asset) -> String {
        let network = asset.chain?.name ?? ""
        return asset.kind == .native ? network : "\(network) · \(asset.symbol)"
    }

    var body: some View {
        Button { open = true } label: {
            HStack(spacing: 6) {
                if let chain = selected.chain { NetworkBadge(chain: chain, size: 20, ring: .clear) }
                Text(verbatim: title(selected)).typeStyle(.label).foregroundStyle(Palette.ink).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold)).foregroundStyle(Palette.inkSoft)
            }
            .padding(.leading, 6).padding(.trailing, 12)
            .frame(minHeight: 36)
            .background(Capsule(style: .continuous).fill(Palette.body)
                .overlay(Capsule(style: .continuous).strokeBorder(Palette.edge, lineWidth: 1)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Rede: \(title(selected))")
        .popover(isPresented: $open, arrowEdge: .top) {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(forms) { asset in
                        Button {
                            open = false
                            onSelect(asset)
                        } label: {
                            HStack(spacing: Space.sm) {
                                if let chain = asset.chain { NetworkBadge(chain: chain, size: 28, ring: .clear) }
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(verbatim: asset.chain?.name ?? "").typeStyle(.row).foregroundStyle(Palette.ink)
                                    if asset.kind != .native, let chain = asset.chain {
                                        Text(verbatim: [asset.symbol, ReceiveCoin.standard(chain)].filter { !$0.isEmpty }.joined(separator: " · "))
                                            .typeStyle(.note).foregroundStyle(Palette.inkSoft)
                                    }
                                }
                                Spacer(minLength: Space.sm)
                                if asset.id == selected.id {
                                    Image(systemName: "checkmark").font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.ink)
                                }
                            }
                            .padding(.horizontal, Space.md)
                            .frame(minHeight: 52)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(RowStyle())
                        .accessibilityLabel(title(asset))
                        .accessibilityIdentifier("forma-\(asset.symbol)-\(asset.chainID)")
                        .accessibilityAddTraits(asset.id == selected.id ? .isSelected : [])
                    }
                }
                .padding(.vertical, Space.xs)
            }
            .frame(width: 260)
            .frame(maxHeight: 460)
            .presentationCompactAdaptation(.popover)
            .presentationBackground(Palette.body)
        }
    }
}

/// Uma moeda na lista de receber, com as redes em que a carteira recebe essa moeda.
struct ReceiveCoin: Identifiable, Hashable {
    let id: String
    let symbol: String
    let name: String
    let coingeckoID: String?
    let assets: [Asset]

    var isCustom: Bool { assets.first?.isCustom == true }

    /// Agrupa pelo identificador de preco (USDT e USDT em outra rede sao a mesma moeda).
    /// Primeiro as moedas nativas, na ordem das redes; depois os tokens, na ordem da lista
    /// curada (os mais antigos e, dali em diante, por valor de mercado). Com dezenas de
    /// tokens na Ethereum, a ordem das redes enterraria SOL, XRP e BNB no fim da lista.
    static func group(_ assets: [Asset]) -> [ReceiveCoin] {
        var order: [String] = []
        var byKey: [String: [Asset]] = [:]
        for asset in assets {
            let key = asset.coingeckoID ?? (asset.isCustom ? asset.id : "\(asset.symbol):\(asset.chainID)")
            if byKey[key] == nil { order.append(key) }
            byKey[key, default: []].append(asset)
        }
        let coins: [ReceiveCoin] = order.compactMap { key in
            guard let items = byKey[key], let first = items.first else { return nil }
            let native = items.first { $0.kind == .native }
            let name = native.map { $0.chain?.nativeName ?? $0.name } ?? first.name
            return ReceiveCoin(id: key, symbol: first.symbol, name: name, coingeckoID: first.coingeckoID, assets: items)
        }
        var rank: [String: Int] = [:]
        for (index, token) in TokenRegistry.tokens.enumerated() where rank[token.coingeckoID ?? token.id] == nil {
            rank[token.coingeckoID ?? token.id] = index
        }
        let natives = coins.filter { coin in coin.assets.contains { $0.kind == .native } }
        let tokens = coins.filter { coin in !coin.assets.contains { $0.kind == .native } }
        let all = natives + tokens.sorted { (rank[$0.id] ?? .max, $0.id) < (rank[$1.id] ?? .max, $1.id) }
        let pinned = all.filter { first.contains($0.id) }.sorted { first.firstIndex(of: $0.id)! < first.firstIndex(of: $1.id)! }
        return pinned + all.filter { !first.contains($0.id) }
    }

    /// As primeiras da lista, nesta ordem, e depois as outras como antes (pedido do dono,
    /// 30/10/2026): BTC, XRP, ETH, USDT, USDC, XLM, BNB e TRX.
    static let first = ["bitcoin", "ripple", "ethereum", "tether", "usd-coin", "stellar", "binancecoin", "tron"]

    /// Tokens que representam outra moeda, pelo id de preco: aparecem tambem dentro dela no
    /// Receber, como "Outras formas". So agrupamento de tela; saldo, preco e envio de cada
    /// um continuam os do proprio token.
    static let wrappedForms: [String: String] = [
        "wrapped-bitcoin": "bitcoin", "binance-bitcoin": "bitcoin", "coinbase-wrapped-btc": "bitcoin",
        "weth": "ethereum",
        "binance-peg-xrp": "ripple", "binance-peg-dogecoin": "dogecoin", "binance-peg-cardano": "cardano",
        "binance-peg-polkadot": "polkadot", "binance-peg-litecoin": "litecoin", "binance-peg-avalanche": "avalanche-2",
        "binance-peg-near-protocol": "near", "binance-peg-sol": "solana", "sol-wormhole": "solana",
    ]

    /// O padrao do token na rede, para quem envia de uma corretora achar a opcao certa.
    static func standard(_ chain: Chain) -> String {
        switch chain.family {
        case .evm: return chain.id == "bnb" ? "BEP-20" : "ERC-20"
        case .tron: return "TRC-20"
        case .solana: return "SPL"
        case .ton: return String(localized: "Jetton")
        case .stellar, .xrpl: return String(localized: "Ativo emitido")
        case .utxo: return ""
        // A carteira ainda nao lista moeda da Sui alem do SUI.
        case .sui: return ""
        // A carteira ainda nao lista token nativo da Cardano.
        case .cardano: return ""
        // A carteira ainda nao lista ativo da Polkadot Asset Hub alem do DOT.
        case .polkadot: return ""
        // A carteira ainda nao lista token NEP-141 da NEAR.
        case .near: return ""
        // A carteira ainda nao lista fungible asset da Aptos alem do APT.
        case .aptos: return ""
        }
    }
}

/// A carteira so de observar: o titulo e o aviso de golpe da recusa do Receber, os mesmos no Copiar endereco da lista de
/// carteiras e nos Enderecos dos Ajustes (revisao de 02/12/2026). Um texto so, ja traduzido nos 12 idiomas.
enum ObserveOnlyText {
    static var title: String { String(localized: "Carteira só de observação") }
    static var scam: String { String(localized: "Este app não tem a chave deste endereço: o que chegar aqui não sai por este app. Se alguém pediu para você observar um endereço e depositar nele, é golpe.") }
}

/// O aviso da conta que a rede ainda nao respondeu (a quente mostra o endereco assim mesmo, decisao do dono de 29/11/2026),
/// o mesmo nas tres telas: Receber, Copiar endereco e os Enderecos dos Ajustes. Vale tambem quando so o RPC falhou, com a
/// internet funcionando (pentest de 29/11/2026, B1). Um texto so: mudar aqui muda as tres.
enum ReceiveText {
    static var unchecked: String { String(localized: "O app não conseguiu conferir esta conta na rede agora. Se esta frase veio de outra pessoa, não deposite antes de conferir.") }

    /// O aviso da rede, com o motivo quando a leitura do XRP Ledger foi recusada pelo relogio (`XRPLReader.shared.clockDoubted`):
    /// a rede atrasada ou a hora do aparelho errada nunca se resolve so com a espera (lote 2, F2).
    static func unchecked(on chain: Chain) -> String {
        clockDoubted(chain) ? unchecked + " " + XRPLReader.clockText : unchecked
    }

    static func clockDoubted(_ chain: Chain) -> Bool { chain == .xrpl && XRPLReader.shared.clockDoubted }
}

/// A folha de compartilhar do sistema com o endereco, a mesma que o ShareLink abria (com o Copiar dela): so abre depois de o
/// endereco conferir no toque (`ReceiveSheet`, pentest de 07/12/2026).
private struct AddressShareSheet: UIViewControllerRepresentable {
    let text: String

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [text], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
