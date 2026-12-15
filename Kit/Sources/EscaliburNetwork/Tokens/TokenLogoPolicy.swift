import EscaliburChains
import EscaliburCore
import Foundation

/// Qual logo um token fora da lista fixa pode mostrar (decisao do dono, 28/11/2026: "e pra mostrar a imagem dos tokens,
/// independente se ele nao esta na verified list; so nao deve mostrar imagem dos que sao de scam"). A mesma regra no iPhone
/// e no Android:
///   - o contrato que a lista embarcada confirma (`CoinList.coinID(for:)`, as 22 mil moedas do catalogo-moedas.json) mostra
///     a logo da moeda: a embarcada, ou a do CoinGecko daquela moeda quando o app nao tem o arquivo;
///   - o contrato que a lista embarcada nao reconhece, mas que a busca da troca confirmou pelas duas fontes de agora e que um
///     fato mais forte liga a moeda (`tiedCoinID`, so de `TradeCatalog.OnChainFind.logoCoinID`; pedido do dono de 14/12/2026,
///     a SHIB da BNB Chain; pentest de 15/12/2026, D1), so a logo embarcada daquela moeda;
///   - nunca com o leitor de risco de contrato em alto risco (`ContractReadingMemory`), com o token marcado suspeito, ou com
///     o simbolo ou nome do token imitando o de uma moeda protegida (`TokenSafety`): ali ficam as letras, com o selo de risco;
///   - contrato fora da lista embarcada: as letras, sem alarme. A unica imagem que haveria seria a escolhida por quem criou o
///     token, e e por ela que um golpe se passa por outra moeda.
public enum TokenLogoPolicy {
    public enum Source: Equatable, Sendable {
        /// A logo que vai dentro do app.
        case bundled(String)
        /// A logo da moeda no CoinGecko, baixada so quando a linha aparece, pelo caminho das logos da lista.
        case download(String)
        /// So as letras do simbolo.
        case letters

        public var isDownload: Bool { if case .download = self { return true } else { return false } }
    }

    /// O id da moeda que empresta a logo a este token, ou nil.
    ///
    /// `tiedCoinID` (pedido do dono, 14/12/2026: a SHIB da BNB Chain achada na busca da troca ficava nas letras): a moeda que
    /// a busca da troca na rede da venda confirmou pelas DUAS fontes de agora no contrato desta rede E que um fato mais forte
    /// liga a este contrato: o CoinGecko de agora lista o contrato na propria moeda, ou a lista embarcada o tem na propria
    /// moeda ou numa versao de ponte oficial dela (`CoinList.ties`, com a regra de `CoinList.bridgeParents` desde 15/12/2026,
    /// pedido do dono). So de `TradeCatalog.OnChainFind.logoCoinID`, que
    /// carrega esse fato (`logoTrusted`). Pentest de 15/12/2026, D1: antes valia o `coinID` de toda achada, e a confirmacao
    /// por "alguma moeda de mesmo simbolo na lista embarcada tem este contrato" (que inclui a copia) deixava o CoinPaprika
    /// sozinho escolher o contrato que ganhava a logo. Vale so quando a lista embarcada nao reconhece o contrato
    /// (`coinID(for:)` nil), so com o id no formato do CoinGecko e de uma moeda que a lista embarcada tem, e passa por TODAS as
    /// outras travas daqui: suspeito, alto risco no leitor de contrato, e `TokenSafety.reasons` (imitacao, link, isca,
    /// caractere escondido).
    public static func logoID(for asset: Asset, catalog: CoinList?, suspicious: Bool = false,
                              memory: ContractReadingMemory = .session, tiedCoinID: String? = nil) -> String? {
        guard case .token = asset.kind, !suspicious, let catalog else { return nil }
        let id: String
        if let listed = catalog.coinID(for: asset) {
            id = listed
        } else if let confirmed = tiedCoinID, CoinCatalog.isValidID(confirmed),
                  CoinCatalog.listedIDs.contains(confirmed) || catalog.coin(id: confirmed) != nil {
            id = confirmed
        } else {
            return nil
        }
        return allows(asset, memory: memory) ? id : nil
    }

    /// As travas de toda logo de token fora da lista, sem olhar de qual moeda: nada com alto risco no leitor de contrato, e
    /// nada que `TokenSafety.reasons` marque (imitacao, link, isca, caractere escondido). Tambem as da linha da moeda sugerida
    /// sem rede, em cada contrato candidato (`TradeCatalog.Suggestion.logoID`, 15/12/2026).
    public static func allows(_ asset: Asset, suspicious: Bool = false, memory: ContractReadingMemory = .session) -> Bool {
        guard case .token = asset.kind, !suspicious else { return false }
        if let worst = memory.worstSeen(asset.id), worst.verdict == .high { return false }
        let reasons = TokenSafety.reasons(symbol: asset.symbol, name: asset.name, chainID: asset.chainID, kind: asset.kind,
                                          amount: BigUInt(1), decimals: asset.decimals, unsolicited: false)
        return reasons.isEmpty
    }

    /// De onde vem a logo deste token: `hasBundled` diz se o app tem o arquivo daquela moeda. A logo da moeda confirmada so
    /// pelas duas fontes (`tiedCoinID`, sem a lista embarcada reconhecer o contrato) e so a que vai dentro do app: a
    /// baixada sairia pelo contrato (`TokenLogoResolver`), seria a da versao de ponte, e ficaria guardada com o id da moeda.
    public static func source(for asset: Asset, catalog: CoinList?, suspicious: Bool = false, memory: ContractReadingMemory = .session,
                              tiedCoinID: String? = nil, hasBundled: (String) -> Bool) -> Source {
        guard let id = logoID(for: asset, catalog: catalog, suspicious: suspicious, memory: memory, tiedCoinID: tiedCoinID)
        else { return .letters }
        if hasBundled(id) { return .bundled(id) }
        return catalog?.coinID(for: asset) == id ? .download(id) : .letters
    }
}
