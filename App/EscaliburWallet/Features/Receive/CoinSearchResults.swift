import EscaliburChains
import EscaliburNetwork
import SwiftUI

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
