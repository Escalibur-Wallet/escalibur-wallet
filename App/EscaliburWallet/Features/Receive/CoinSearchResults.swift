import EscaliburChains
import EscaliburNetwork
import SwiftUI
import UIKit

/// A pesquisa geral de moedas, a mesma em Receber e no Mercado: o que o CoinGecko (ou a lista embarcada) acha para o texto,
/// fora do que a tela ja mostra em cima, com linhas que brilham enquanto a resposta chega. A resposta vem do
/// `CoinSearchStore`, que nao manda ao CoinGecko o texto que parece palavras de carteira ou chave privada.
///
/// O toque: sem `onSelect`, a linha empurra o resultado e a tela diz o destino (`navigationDestination(for:
/// CoinSearchResult.self)`, o Receber); com ele, a tela decide (o Mercado: a pagina da moeda, ou o Receber).
struct CoinSearchResults: View {
    let query: String
    /// Os ids do CoinGecko das moedas que a tela ja mostra em cima: nao repetem aqui.
    let listedIDs: Set<String>
    /// Nada em cima casou com o texto: sem resultado aqui, aparece o "Nenhuma moeda".
    let nothingListed: Bool
    /// So o Mercado: as moedas da lista verificada fora das maiores entram antes do titulo "fora da lista verificada", sem
    /// titulo, para o titulo nunca dizer "fora" de uma verificada.
    var verifiedIDs: Set<String> = []
    var surface: Palette.Surface = .body
    var ringColor: Color = Palette.body
    /// O aviso quando as fontes nao respondem, dizendo o que ficou em cima. Nil: o de Receber ("so as moedas verificadas").
    var failureNote: String? = nil
    /// A linha que nao abre nada (no Mercado, a moeda achada so pelo CoinPaprika numa carteira so de observar, que nao recebe
    /// pelo app): sem toque e sem a seta.
    var inert: (@MainActor (CoinSearchResult) -> Bool)? = nil
    var onSelect: (@MainActor (CoinSearchResult) -> Void)? = nil

    /// A busca sai so com 2 caracteres ou mais.
    static func isSearching(_ query: String) -> Bool { query.trimmingCharacters(in: .whitespaces).count >= 2 }

    /// Um teto acima de qualquer chave: a conferencia do segredo roda no desenho da tela, e a busca para em 60.
    static let maxLength = 128

    /// Os ids do CoinGecko da lista verificada: a moeda de cada rede e os tokens do `TokenRegistry`.
    static let verifiedIDs: Set<String> = Set(Chain.all.map(\.coingeckoID)).union(TokenRegistry.tokens.compactMap(\.coingeckoID))

    private var search: CoinSearchStore { .shared }

    var body: some View {
        switch search.status(query) {
        case .loaded(let results)?:
            let shown = results.filter { !listedIDs.contains($0.id) }
            let verified = shown.filter { verifiedIDs.contains($0.id) }
            let others = shown.filter { !verifiedIDs.contains($0.id) }
            ForEach(verified) { row($0) }
            if !others.isEmpty {
                sectionTitle(String(localized: "Mais moedas, fora da lista verificada"))
                ForEach(others) { row($0) }
            } else if verified.isEmpty && nothingListed {
                note(String(localized: "Nenhuma moeda com esse nome ou símbolo."))
            }
        case .failed?:
            VStack(alignment: .leading, spacing: Space.xs) {
                note(failureNote ?? String(localized: "O CoinGecko não respondeu agora. Aparecem só as moedas verificadas."))
                TertiaryButton(title: String(localized: "Buscar de novo")) {
                    search.retry(query)
                    Task { await search.search(query) }
                }
                    .padding(.horizontal, Space.gutter)
            }
        case .phrase?:
            note(String(localized: "Isto parece o começo das palavras de uma carteira, e a busca não saiu do iPhone. As palavras só se digitam ao importar uma carteira."))
        case .privateKey?:
            note(String(localized: "Isto parece uma chave privada, e a busca não saiu do iPhone. Não mostre essa chave a ninguém."))
        case .loading?, .retrying?, nil:
            sectionTitle(String(localized: "Mais moedas, fora da lista verificada"))
            ForEach(0..<3, id: \.self) { _ in placeholderRow }
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).typeStyle(.note).foregroundStyle(Palette.inkSoft)
            .padding(.horizontal, Space.gutter).padding(.top, Space.md).padding(.bottom, Space.xxs)
    }

    private func note(_ text: String) -> some View {
        Text(text).typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Space.gutter).padding(.top, Space.md)
    }

    /// O lugar de uma moeda enquanto a busca responde.
    private var placeholderRow: some View {
        HStack(spacing: Space.sm) {
            ShimmerBar(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 6) {
                ShimmerBar(width: 72, height: 14)
                ShimmerBar(width: 140, height: 12)
            }
            Spacer()
        }
        .padding(.horizontal, Space.gutter).frame(minHeight: Height.row)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func row(_ result: CoinSearchResult) -> some View {
        if inert?(result) == true {
            rowLabel(result, opens: false)
        } else if let onSelect {
            Button { onSelect(result) } label: { rowLabel(result) }
                .buttonStyle(RowStyle(surface: surface))
        } else {
            NavigationLink(value: result) { rowLabel(result) }
                .buttonStyle(RowStyle(surface: surface))
        }
    }

    private func rowLabel(_ result: CoinSearchResult, opens: Bool = true) -> some View {
        HStack(spacing: Space.sm) {
            CoinLogo(coingeckoID: result.id, symbol: result.symbol, size: 36, remoteURL: result.image, ringColor: ringColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: result.symbol).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1)
                Text(verbatim: result.name).typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1)
            }
            Spacer()
            if opens {
                Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
            }
        }
        .padding(.horizontal, Space.gutter).frame(minHeight: Height.row)
    }
}

// MARK: O contrato colado (pedido do dono, 14/12/2026)

/// O contrato colado numa busca de moeda, nas cinco telas (Receber, Mercado, a escolha do token da troca, Enviar e os alertas):
/// o `ContractLookup` do Kit, com o que esta carteira tem. Nada sai do aparelho: so a lista verificada, as custom, os tokens que
/// a carteira tem ou ja usou numa troca e a lista do CoinGecko que vai dentro do app. A leitura na rede so sai no toque na
/// linha de buscar na rede, que abre o Adicionar moeda.
@MainActor
enum ContractSearch {
    /// O texto tem cara de contrato (ou emissor) em alguma rede com moeda custom, e nao e segredo: a tela troca a busca por nome
    /// pelas linhas daqui.
    static func isContract(_ query: String) -> Bool {
        ContractLookup.looksLikeContract(query)
    }

    /// As redes com moeda custom em que a carteira tem conta.
    static func accountChains(_ session: AppSession) -> [Chain] {
        let accounts = Set(session.selectedWallet?.accounts.map(\.chainID) ?? [])
        return Chain.all.filter { accounts.contains($0.id) && CustomToken.supports($0) }
    }

    /// As linhas do contrato nas redes `chains`. `catalog`: a lista de dentro do app (nil enquanto nao foi lida: a moeda dela
    /// entra quando chega).
    static func matches(_ query: String, chains: [Chain], session: AppSession, portfolio: Portfolio, catalog: CoinList?) -> [ContractLookup.Match] {
        let held = chains.flatMap { portfolio.balance($0)?.unlisted ?? [] }
        let usedIDs = session.selectedWallet.map { session.metadata.tradedIDs(for: $0.id) } ?? []
        let traded = (session.metadata.tradedAssets ?? []).filter { usedIDs.contains($0.id) }
        return ContractLookup.resolveOffline(query, chains: chains, custom: session.metadata.customTokens, held: held, traded: traded,
                                             list: catalog)
    }

    /// A logo de uma linha: so a que vai dentro do app, pelo id da moeda. Nada e baixado por um contrato colado (a pergunta pela
    /// logo de um contrato tambem identifica o aparelho); sem a logo no pacote, as letras.
    static func bundledLogo(_ coinID: String?) -> String? {
        guard let coinID, UIImage(named: "logo-\(coinID)") != nil else { return nil }
        return coinID
    }
}

/// O Adicionar moeda aberto por uma linha do contrato colado: a rede (quando a tela tem uma so) e o contrato.
struct ContractAddPick: Identifiable {
    let id = UUID()
    let preset: AddCustomTokenView.Preset
    /// O ativo da linha tocada (o da lista de dentro, o que a carteira tem, o usado numa troca): a troca escolhe a custom salva
    /// com o mesmo contrato. Nil na linha de buscar na rede.
    let asset: Asset?

    init(_ match: ContractLookup.Match, chain: Chain? = nil) {
        preset = AddCustomTokenView.Preset(chain: chain ?? match.asset?.chain ?? match.chain, kind: match.kind)
        asset = match.asset
    }
}

/// As linhas do contrato colado, a mesma peca nas cinco telas. A tela diz quais ficam (`keep`) e o que o toque faz (`onSelect`).
/// A da lista verificada aparece como em qualquer lugar (a logo dela, sem selo); a custom com o selo dela (ou o de suspeita, se
/// imita uma protegida); a de fora da lista com o selo de nao verificada; e a de buscar na rede com o contrato encurtado.
struct ContractMatchRows: View {
    @Environment(AppSession.self) private var session
    @Environment(Portfolio.self) private var portfolio
    let query: String
    let chains: [Chain]
    var keep: (ContractLookup.Match) -> Bool = { _ in true }
    var surface: Palette.Surface = .body
    var ringColor: Color = Palette.body
    /// O texto da direita da linha (a quantidade na troca), no lugar da seta.
    var trailing: ((Asset) -> String?)? = nil
    let onSelect: (ContractLookup.Match) -> Void
    @State private var catalog: CoinList? = EmbeddedCatalog.loaded

    var body: some View {
        let shown = ContractSearch.matches(query, chains: chains, session: session, portfolio: portfolio, catalog: catalog).filter(keep)
        Color.clear.frame(height: 0)
            .task { if catalog == nil { catalog = await EmbeddedCatalog.load() } }
        if shown.isEmpty {
            Text("Nenhuma moeda com este contrato.")
                .typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, Space.gutter).padding(.top, Space.md)
                .accessibilityIdentifier("contrato-nada")
        }
        ForEach(shown) { match in
            Button { onSelect(match) } label: { label(match) }
                .buttonStyle(RowStyle(surface: surface))
                .accessibilityIdentifier("contrato-\(match.source.rawValue)-\(match.chain?.id ?? "redes")")
        }
    }

    @ViewBuilder
    private func label(_ match: ContractLookup.Match) -> some View {
        HStack(spacing: Space.sm) {
            if let asset = match.asset {
                assetLogo(match, asset)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: asset.symbol).typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(1)
                        badge(match)
                    }
                    HStack(spacing: 0) {
                        Text(verbatim: asset.name).typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1)
                        // O nome da moeda encolhe antes; a rede fica inteira.
                        Text(verbatim: " · " + (asset.chain?.name ?? asset.chainID))
                            .typeStyle(.note).foregroundStyle(Palette.inkSoft).lineLimit(1).fixedSize().layoutPriority(1)
                    }
                }
                Spacer()
                if let text = trailing?(asset) {
                    Text(verbatim: text).typeStyle(.note).foregroundStyle(Palette.ink)
                } else {
                    Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                }
            } else {
                Image(systemName: "magnifyingglass").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.ink)
                    .frame(width: 36, height: 36).background(Circle().fill(Palette.control))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Buscar este contrato na rede").typeStyle(.row).foregroundStyle(Palette.ink).lineLimit(2)
                    Text(verbatim: match.shortReference + (match.chain.map { " · " + $0.name } ?? ""))
                        .font(TypeStyle.mono.font).foregroundStyle(Palette.inkSoft).lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
            }
        }
        .padding(.horizontal, Space.gutter).frame(minHeight: Height.row)
    }

    /// A logo: a da lista verificada pelo id dela; fora da lista, so a que vai dentro do app pelo id que a lista de dentro
    /// confirma no contrato, pela regra inteira de `TokenLogoPolicy` (`Match.logoID`: nunca com imitacao, alto risco ja visto
    /// no leitor de contrato ou isca no nome; pentest de 15/12/2026, D9). Nenhuma e baixada aqui (sem `logoAsset` e sem
    /// `remoteURL`).
    @ViewBuilder
    private func assetLogo(_ match: ContractLookup.Match, _ asset: Asset) -> some View {
        if match.source == .listed {
            CoinLogo(coingeckoID: asset.coingeckoID, symbol: asset.symbol, size: 36, network: asset.chain, ringColor: ringColor)
        } else {
            let bundled = ContractSearch.bundledLogo(match.logoID(list: catalog ?? EmbeddedCatalog.loaded))
            CoinLogo(coingeckoID: bundled, symbol: asset.symbol, size: 36, network: asset.chain, ringColor: ringColor,
                     unverified: bundled == nil, suspicious: match.imitates)
        }
    }

    @ViewBuilder
    private func badge(_ match: ContractLookup.Match) -> some View {
        switch match.source {
        case .listed: EmptyView()
        case .custom: TokenBadge(match.imitates ? .suspicious : .custom)
        case .held, .traded, .catalog, .unknown: TokenBadge(.unverified)
        }
    }
}

extension View {
    /// A pesquisa geral do texto: o teto de caracteres e a pergunta ao `CoinSearchStore` a cada mudanca, numa tarefa que o
    /// SwiftUI cancela quando o texto muda de novo.
    func coinSearch(_ query: Binding<String>) -> some View {
        modifier(CoinSearchTask(query: query))
    }
}

private struct CoinSearchTask: ViewModifier {
    @Binding var query: String

    func body(content: Content) -> some View {
        content
            .onChange(of: query) { _, new in
                if new.count > CoinSearchResults.maxLength { query = String(new.prefix(CoinSearchResults.maxLength)) }
            }
            .task(id: CoinSearchStore.key(query)) {
                guard CoinSearchResults.isSearching(query) else { return }
                await CoinSearchStore.shared.search(query)
            }
    }
}
