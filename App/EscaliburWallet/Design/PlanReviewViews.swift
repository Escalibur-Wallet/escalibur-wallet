import EscaliburChains
import SwiftUI

/// Os valores do plano que se conferem caractere por caractere (destino, tag, memo,
/// contrato, oferta), exatamente como o planejador os pos na transacao. Envio e troca
/// usam a mesma placa: a revisao mostra o plano, nunca a intencao.
struct PlanVerbatimPlate: View {
    let review: PlanReview
    /// Na troca e na ordem, os enderecos (destinatario, que e a propria conta, contratos e
    /// quem fica autorizado) ficam atras de um toque. No envio, o destino fica sempre a
    /// vista: e o que a pessoa confere antes de assinar.
    var collapsible = false
    /// No envio, so o destino e o que vai com ele (tag, memo): contrato, mint e emissor do
    /// token ficam de fora (pedido do dono, 14/10/2026).
    var onlyDestination = false
    @State private var expanded = false

    var body: some View {
        let lines = review.lines.filter { $0.verbatim && !(onlyDestination && $0.role == .assetReference) }
        if !lines.isEmpty, collapsible {
            expander(lines)
        } else if !lines.isEmpty {
            VStack(alignment: .leading, spacing: Space.sm) {
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    VStack(alignment: .leading, spacing: Space.xs) {
                        Text(label(line)).typeStyle(.note).foregroundStyle(Palette.plateMuted)
                        if Self.looksLikeAddress(line.value) {
                            AddressBlocks(address: line.value, onPlate: true)
                        } else {
                            Text(verbatim: line.value).font(TypeStyle.mono.font).fontWeight(.bold).foregroundStyle(Palette.plateInk)
                        }
                    }
                    .padding(.top, index == 0 ? 0 : Space.xs)
                }
            }
            .padding(Space.base)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(LacquerPlate(cut: 20).fill(Palette.live))
        }
    }

    private func label(_ line: PlanReview.Line) -> String {
        line.role == .recipient ? KnownExchanges.name(for: line.value).map { String(localized: "Para \($0)") } ?? line.label : line.label
    }

    /// Na troca e na ordem: um cartao escuro so, com a linha que abre e fecha e os enderecos
    /// embaixo, no mesmo cartao. A placa clara de metal ficou so para o destino do envio
    /// (pedido do dono, 17/10/2026).
    private func expander(_ lines: [PlanReview.Line]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(Motion.fade) { expanded.toggle() } } label: {
                HStack(spacing: Space.sm) {
                    Image(systemName: "doc.text.magnifyingglass").font(.system(size: 15, weight: .medium)).foregroundStyle(Palette.inkSoft)
                    Text(lines.count == 1 ? "Ver o endereço" : "Ver endereços e contratos (\(lines.count))")
                        .typeStyle(.row).foregroundStyle(Palette.ink)
                    Spacer()
                    Image(systemName: "chevron.down").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.inkMuted)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
                .frame(minHeight: Height.row)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? String(localized: "aberto") : String(localized: "fechado"))
            .accessibilityIdentifier("revisao-enderecos")
            if expanded {
                VStack(alignment: .leading, spacing: Space.md) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        VStack(alignment: .leading, spacing: Space.xxs) {
                            Text(label(line)).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                            if Self.looksLikeAddress(line.value) {
                                AddressBlocks(address: line.value)
                            } else {
                                Text(verbatim: line.value).font(TypeStyle.mono.font).fontWeight(.semibold).foregroundStyle(Palette.ink)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .padding(.bottom, Space.md)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.body))
        // Fechando, o texto nao vaza do cartao durante a animacao.
        .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
    }

    static func looksLikeAddress(_ value: String) -> Bool {
        value.count >= 26 && !value.contains(" ")
    }
}

/// As demais linhas do plano, rotulo a esquerda e valor a direita.
struct PlanDetailLines: View {
    let review: PlanReview
    var extra: [(String, String)] = []

    var body: some View {
        DetailRows(rows: review.lines.filter { !$0.verbatim }.map { ($0.label, $0.value) } + extra)
    }
}

/// Linhas de rotulo e valor: `note inkSoft` a esquerda, `note ink` a direita, sem cor nem peso. Do
/// tamanho de texto `accessibility1` em diante, o valor desce para baixo do rotulo. A revisao do plano e
/// o teste de compra e venda da leitura do contrato usam as mesmas.
struct DetailRows: View {
    let rows: [(String, String)]
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                Group {
                    if typeSize >= .accessibility1 {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.0).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                            Text(row.1).typeStyle(.note).foregroundStyle(Palette.ink)
                        }
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 0) {
                            Text(row.0).typeStyle(.note).foregroundStyle(Palette.inkSoft)
                            Spacer(minLength: Space.sm)
                            Text(row.1).typeStyle(.note).foregroundStyle(Palette.ink).multilineTextAlignment(.trailing)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// O texto de cada aviso do plano, igual em todas as telas que assinam.
enum PlanWarningText {
    /// O que a rede pede junto do endereco. A frase muda inteira com o nome (genero e
    /// ordem mudam de idioma para idioma), por isso o tipo e nao o substantivo.
    enum TagKind { case tag, memo, comment }

    static func text(_ warning: PlanReview.Warning, tag: TagKind = .tag, chain: Chain? = nil) -> String {
        switch warning {
        case .firstSendToAddress: return String(localized: "Primeira vez que você envia para este endereço.")
        case .lookalikeAddress(let known):
            // Nome da NEAR: o aviso e o do nome (revisao de seguranca, 09/11/2026).
            if let chain, AddressPoisoning.wholeNEARName(known, chain: chain) != nil { return String(localized: "Nome parecido com \(known).") }
            return String(localized: "Endereço parecido com \(Fmt.address(known, chain: chain)).")
        case .noDestinationTag:
            switch tag {
            case .tag: return String(localized: "Sem tag de destino. Se o destino for uma exchange, confira na tela de depósito se ela pede: sem isso o valor não chega na sua conta de lá.")
            case .memo: return String(localized: "Sem memo. Se o destino for uma exchange, confira na tela de depósito se ela pede: sem isso o valor não chega na sua conta de lá.")
            case .comment: return String(localized: "Sem comentário. Se o destino for uma exchange, confira na tela de depósito se ela pede: sem isso o valor não chega na sua conta de lá.")
            }
        case .destinationIsContract: return String(localized: "O destino é um contrato, não uma carteira comum.")
        case .highFee(let percent): return String(localized: "A taxa é \(Fmt.grouped(percent, fractionDigits: 1))% do valor.")
        case .activatesAccount(let minimum): return String(localized: "Este envio ativa a conta de destino (mínimo \(minimum)).")
        case .unverifiedToken(let symbol): return String(localized: "\(symbol) não está na lista de tokens verificados.")
        case .unlimitedApproval: return String(localized: "Autorização sem limite.")
        case .highPriceImpact(let percent, _):
            // A partir de 15%, a frase do formulario, sem a perda: ela precisa do ativo comprado e do preco, e a revisao da troca
            // a monta (`TradeReviewFlow.warningText`).
            if TradeImpactGap.isSevere(percent: percent) {
                return String(localized: "Esta troca perde \(TradeText.feePercent(UInt32(clamping: max(0, TradeImpactGap.bps(percent: percent) ?? 0)))) para o impacto no preço.")
            }
            return String(localized: "Impacto no preço de \(Fmt.grouped(percent, fractionDigits: 1))%.")
        case .binancePeg(let symbol):
            let original = symbol == "USDC" ? String(localized: "USDC da Circle")
                : symbol == "USDT" ? String(localized: "USDT da Tether") : String(localized: "ETH da rede Ethereum")
            return String(localized: "Na BNB, o \(symbol) é o da Binance (Binance-Peg). Ele vale enquanto a Binance mantiver o lastro e o resgate: não é o \(original).")
        case .publicMempool:
            return String(localized: "Nesta rede a troca passa pela fila pública, sem proteção contra robôs: eles podem comprar antes e vender depois. O mínimo garantido continua valendo, mas o que ficar entre a estimativa e ele pode não chegar.")
        case .uncomparedPrice:
            return String(localized: "Não há preço de referência do mercado: o preço desta troca não foi comparado com o mercado.")
        case .belowMarket(let bps, _):
            // So a porcentagem: a perda (acima de 15%) precisa do ativo comprado e do preco, e a revisao da troca a monta
            // (`TradeReviewFlow.warningText`).
            return String(localized: "Esta cotação está \(TradeText.feePercent(UInt32(max(0, bps)))) abaixo do preço de mercado.")
        }
    }
}
