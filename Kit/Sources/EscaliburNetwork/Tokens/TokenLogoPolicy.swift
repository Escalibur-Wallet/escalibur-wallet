import EscaliburChains
import EscaliburCore
import Foundation

/// Qual logo um token fora da lista fixa pode mostrar (decisao do dono, 28/11/2026: "e pra mostrar a imagem dos tokens,
/// independente se ele nao esta na verified list; so nao deve mostrar imagem dos que sao de scam"). A mesma regra no iPhone
/// e no Android:
///   - o contrato que a lista embarcada confirma (`CoinList.coinID(for:)`, as 22 mil moedas do catalogo-moedas.json) mostra
///     a logo da moeda: a embarcada, ou a do CoinGecko daquela moeda quando o app nao tem o arquivo;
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
    public static func logoID(for asset: Asset, catalog: CoinList?, suspicious: Bool = false,
                              memory: ContractReadingMemory = .session) -> String? {
        guard case .token = asset.kind, !suspicious, let catalog, let id = catalog.coinID(for: asset) else { return nil }
        if let worst = memory.worstSeen(asset.id), worst.verdict == .high { return nil }
        let reasons = TokenSafety.reasons(symbol: asset.symbol, name: asset.name, chainID: asset.chainID, kind: asset.kind,
                                          amount: BigUInt(1), decimals: asset.decimals, unsolicited: false)
        guard reasons.isEmpty else { return nil }
        return id
    }

    /// De onde vem a logo deste token: `hasBundled` diz se o app tem o arquivo daquela moeda.
    public static func source(for asset: Asset, catalog: CoinList?, suspicious: Bool = false, memory: ContractReadingMemory = .session,
                              hasBundled: (String) -> Bool) -> Source {
        guard let id = logoID(for: asset, catalog: catalog, suspicious: suspicious, memory: memory) else { return .letters }
        return hasBundled(id) ? .bundled(id) : .download(id)
    }
}
