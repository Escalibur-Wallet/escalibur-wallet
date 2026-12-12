import EscaliburChains
import SwiftUI

/// O selo de um token que nao e da lista conferida: "Custom" (o dono adicionou),
/// "Não verificado" (chegou na conta) ou "Suspeito" (cara de golpe). Texto em caixa
/// normal, sem cor de marca: a cor so aparece no suspeito, em ambar.
struct TokenBadge: View {
    enum Kind { case custom, unverified, suspicious }
    let kind: Kind

    var body: some View {
        Text(title)
            .typeStyle(.label)
            .foregroundStyle(foreground)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .frame(height: Height.badge)
            .background(RoundedRectangle(cornerRadius: Radius.badge, style: .continuous).fill(background))
            .accessibilityLabel(title)
    }

    private var title: String {
        switch kind {
        case .custom: return String(localized: "Custom")
        case .unverified: return String(localized: "Não verificado")
        case .suspicious: return String(localized: "Suspeito")
        }
    }

    private var foreground: Color {
        switch kind {
        case .custom: return Palette.ink
        case .unverified: return Palette.inkSoft
        case .suspicious: return Palette.caution
        }
    }

    private var background: Color {
        switch kind {
        case .custom: return Palette.control
        case .unverified: return Palette.rail
        case .suspicious: return Palette.cautionTint
        }
    }

    init(_ kind: Kind) { self.kind = kind }

    /// O selo da moeda que o dono adicionou: "Custom", ou "Suspeito" quando ela imita uma protegida (pentest final, C3). O
    /// aviso de quando ela foi adicionada vale em toda linha: lista, detalhe e envio. Nil fora das moedas custom.
    init?(custom asset: Asset?) {
        guard let asset, asset.isCustom else { return nil }
        kind = TokenSafety.imitates(asset) ? .suspicious : .custom
    }

    /// O selo de um ativo, ou nenhum para a lista conferida.
    init?(asset: Asset, suspicious: Bool = false) {
        if suspicious { kind = .suspicious; return }
        switch asset.origin {
        case .custom: kind = .custom
        case .discovered: kind = .unverified
        case nil: return nil
        }
    }
}

/// O que a tela diz de cada motivo de suspeita.
enum TokenReasonText {
    static func text(_ reason: TokenSafety.Reason) -> String {
        switch reason {
        case .link: return String(localized: "O nome ou o símbolo traz um site ou um @. É o jeito mais comum de levar alguém a uma página que pede a senha da carteira.")
        case .bait: return String(localized: "O nome usa isca: resgate, prêmio, bônus, airdrop, visite.")
        case .imitation: return String(localized: "O nome ou o símbolo imita o de uma moeda conhecida, com outro contrato.")
        case .dust: return String(localized: "Chegou uma quantia mínima sem você pedir. Serve para o endereço de quem mandou aparecer no seu histórico.")
        case .flaggedBySource: return String(localized: "A própria fonte da rede marca este token como golpe.")
        case .hiddenCharacters: return String(localized: "O nome tem caracteres invisíveis ou que invertem o texto.")
        }
    }

    /// O aviso que vale para todo token fora da lista.
    static let anyoneCanCreate = String(localized: "Qualquer pessoa cria um token com qualquer nome e qualquer símbolo. Este não está na lista conferida da Escalibur: o nome e o símbolo foram escritos por quem criou o contrato. Não abra sites que aparecem no nome e não conecte esta carteira a nada que o token peça.")
}

/// Letras do simbolo para o logo de um token sem logo embarcado: so letras e digitos
/// ASCII, ate dois. Simbolo de golpe com letra cirilica ou emoji nao chega ao logo.
enum TokenGlyph {
    static func letters(_ symbol: String) -> String {
        String(symbol.unicodeScalars.filter { $0.isASCII && CharacterSet.alphanumerics.contains($0) }.prefix(2).map(Character.init)).uppercased()
    }
}
