import EscaliburCore
import Foundation

/// Um numero decimal exato, como o dono digita ou o oraculo devolve: `mantissa / 10^scale`.
/// Serve ao preco-alvo da ordem limite e ao preco de oraculo; nunca passa por `Double`.
public struct TradeDecimal: Sendable, Equatable {
    public let mantissa: BigUInt
    public let scale: Int

    /// Aceita digitos com um separador decimal, virgula ou ponto (`3000`, `3000,5`,
    /// `0.00042`). Recusa sinal, expoente, separador de milhar e mais de 36 casas.
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= 80 else { return nil }
        var integer = ""
        var fraction = ""
        var seenSeparator = false
        for character in trimmed {
            if character == "," || character == "." {
                guard !seenSeparator else { return nil }
                seenSeparator = true
            } else if character.isASCII, character.isNumber {
                if seenSeparator { fraction.append(character) } else { integer.append(character) }
            } else {
                return nil
            }
        }
        guard !(integer.isEmpty && fraction.isEmpty), fraction.count <= 36 else { return nil }
        guard let mantissa = BigUInt(decimal: (integer.isEmpty ? "0" : integer) + fraction) else { return nil }
        self.mantissa = mantissa
        self.scale = fraction.count
    }

    public init(mantissa: BigUInt, scale: Int) {
        self.mantissa = mantissa
        self.scale = scale
    }

    public var isZero: Bool { mantissa.isZero }
}

/// O campo de numero da troca, da ordem limite e da ponte (pentest final de 07/12/2026): o que o dono ve no campo e
/// exatamente o que o leitor le (`NumberStyle.typedAmount`, o unico leitor dos dois apps).
///
/// O texto guardado e "limpo" (so algarismos e, no maximo, um decimal da regiao) ou e um texto colado que o leitor nao
/// entende, guardado como veio para a tela mostrar o campo em erro. O milhar da regiao so existe na tela (`shown`).
///
/// - Digitando (um caractere por vez): o ponto ou a virgula tocados viram o decimal da regiao na hora (o teclado que so tem
///   "." no Brasil escreve ","); um segundo decimal e ignorado; o resto que nao e algarismo nao entra.
/// - Colando (ou trocando varios caracteres de uma vez): o texto vai ao leitor. Se ele entende ("1.000" no Brasil e mil,
///   "1.000,50", "0,05"), fica o valor limpo, e a tela mostra com o milhar ("1.000"). Se nao entende ("1.5" no Brasil), o
///   texto fica como veio e o campo fica em erro: nada e adivinhado. Uma excecao, onde nao ha o que adivinhar: o outro
///   sinal depois de nada ou so de zeros ("0.05", ".5", "0.0000000002") so pode ser decimal, e vira o da regiao.
///
/// O Android repete esta regra em Kotlin (`EntradaDeNumero`, ui/trocar/Componentes.kt): la o texto do campo e o guardado
/// (o milhar e so visual), e `shown` e o proprio texto.
public enum TradeAmountInput {
    public static let maximumLength = 40
    /// As casas com que o leitor e consultado so para saber se o texto e um numero: o campo certo le com as do ativo.
    static let probeDecimals = 60

    /// So algarismos e, no maximo, um decimal da regiao.
    public static func isClean(_ raw: String, style: NumberStyle = .current) -> Bool {
        let parts = raw.components(separatedBy: style.decimal)
        return parts.count <= 2 && parts.allSatisfy { $0.allSatisfy(isDigit) }
    }

    /// O que o campo mostra: o limpo com o milhar da regiao ("10000000,5" vira "10.000.000,5"); o resto, como esta.
    public static func shown(_ raw: String, style: NumberStyle = .current) -> String {
        guard isClean(raw, style: style) else { return raw }
        let parts = raw.components(separatedBy: style.decimal)
        return style.group(parts[0]) + (parts.count == 2 ? style.decimal + parts[1] : "")
    }

    /// O texto guardado depois de uma edicao do campo. `raw`: o guardado ate aqui; `new`: o que o campo passou a ter;
    /// `grouped`: o campo mostra `shown(raw)` (iOS) ou o proprio `raw` (Android, com o milhar so visual).
    public static func edited(_ new: String, from raw: String, grouped: Bool, style: NumberStyle = .current) -> String {
        let old = grouped ? shown(raw, style: style) : raw
        if isClean(raw, style: style), let edit = singleEdit(Array(new), of: Array(old)) {
            if let typed = edit.inserted, typed == "." || typed == "," {
                // O separador tocado e o decimal da regiao. Ja havendo um, a tecla nao faz nada.
                guard !raw.contains(style.decimal) else { return raw }
                return limited(String(edit.prefix.filter(isDigit)) + style.decimal + String(edit.suffix.filter(isDigit)))
            }
            // Um algarismo a mais, a menos ou trocado: sai o milhar que a propria tela pos, e o que nao e numero.
            let decimal = Character(style.decimal)
            return limited(String(new.filter { isDigit($0) || $0 == decimal }))
        }
        // O campo ainda mostrava um milhar antigo (13/12/2026): a tecla continua tecla, e nao vira texto colado.
        if grouped, isClean(raw, style: style), let healed = staleGrouping(new, old: old, raw: raw, style: style) { return healed }
        // Colado: o leitor decide.
        var candidate = limited(new.filter { !" \u{00A0}\u{202F}\u{2009}\n\t".contains($0) })
        guard !candidate.isEmpty else { return candidate }
        if style.typedAmount(candidate, decimals: probeDecimals) == nil {
            // O leitor recusou. O unico caso em que o outro sinal so pode ser decimal: um so, sem o decimal da regiao, e
            // antes dele nada ou so zeros ("0.05", ".5", "0.0000000002" e "00.1" no Brasil; ",5" e "0,05" em ingles).
            // Milhar nunca comeca com zero. E o preco copiado de um site: antes ficava o campo em erro e o botao morto.
            guard let fixed = leadingZeroDecimal(candidate, style: style), style.typedAmount(fixed, decimals: probeDecimals) != nil else {
                return candidate
            }
            candidate = fixed
        }
        return isClean(candidate, style: style) ? candidate : candidate.replacingOccurrences(of: style.groupSeparator, with: "")
    }

    /// `text` com o outro sinal ("." onde o decimal e ",", "," onde e ".") trocado pelo decimal da regiao, so quando ele
    /// nao pode ser milhar: aparece uma vez, nao ha decimal da regiao, e a parte antes dele e vazia ou so zeros. "1.5" e
    /// "1.000" nao entram (ambiguos: "1.000" e mil no Brasil, e "1.5" continua recusado). `nil`: nao e o caso.
    static func leadingZeroDecimal(_ text: String, style: NumberStyle) -> String? {
        let other: Character
        switch style.decimal {
        case ",": other = "."
        case ".": other = ","
        default: return nil
        }
        guard !text.contains(style.decimal), text.filter({ $0 == other }).count == 1, let index = text.firstIndex(of: other),
              text[..<index].allSatisfy({ $0 == "0" })
        else { return nil }
        return String(text[..<index]) + style.decimal + String(text[text.index(after: index)...])
    }

    /// A linha de erro embaixo de um campo de numero cujo texto o leitor nao le com as casas do campo; `nil` com o campo
    /// vazio ou lido. Antes o campo so ficava vermelho e o botao morto, sem explicacao. O texto que nem e numero para o
    /// leitor (colado com o separador de outra regiao): o separador certo da regiao. O numero com casas demais para o
    /// ativo: quantas ele aceita.
    public static func fieldNote(_ raw: String, decimals: Int, style: NumberStyle = .current) -> String? {
        guard !raw.isEmpty, style.typedAmount(raw, decimals: decimals) == nil else { return nil }
        guard style.typedAmount(raw, decimals: max(decimals, probeDecimals)) == nil else {
            return kitText("Casas decimais demais. Este campo aceita até \(decimals).")
        }
        switch style.decimal {
        case ",": return kitText("Não entendi este número. Use vírgula nas casas decimais.")
        case ".": return kitText("Não entendi este número. Use ponto nas casas decimais.")
        default: return kitText("Não entendi este número.")
        }
    }

    /// O campo nem sempre mostra `shown(raw)` quando a tecla seguinte chega (13/12/2026, o dono via "Use ponto nas casas
    /// decimais" digitando a quantidade da ordem limite): apagar logo depois de um milhar tira so o milhar e o guardado nao
    /// muda, o segundo decimal ignorado fica na tela, e duas teclas rapidas chegam antes de a tela reagrupar. A tecla
    /// seguinte entao difere da tela certa por mais de um caractere, ia ao leitor como texto colado, e o leitor recusava o
    /// milhar fora do lugar que a propria tela tinha posto.
    ///
    /// Vale como tecla, e nao como colado, so quando: o texto tem apenas algarismos, o milhar e o decimal da regiao; nao tem
    /// mais milhares do que a tela mostrava (o colado "1.5" depois de "1" no Brasil traz um a mais e continua indo ao
    /// leitor); e, sem os milhares, difere do guardado por um caractere so. O segundo decimal que a tecla ignorada deixou na
    /// tela sai. `nil`: nao e o caso, o leitor decide.
    static func staleGrouping(_ new: String, old: String, raw: String, style: NumberStyle) -> String? {
        guard style.groupSeparator.count == 1, style.decimal.count == 1 else { return nil }
        let group = Character(style.groupSeparator), decimal = Character(style.decimal)
        guard group != decimal, new.allSatisfy({ isDigit($0) || $0 == group || $0 == decimal }),
              new.filter({ $0 == group }).count <= old.filter({ $0 == group }).count
        else { return nil }
        var stripped = new.filter { $0 != group }
        switch stripped.filter({ $0 == decimal }).count {
        case 0, 1:
            break
        case 2 where raw.contains(decimal):
            guard let last = stripped.lastIndex(of: decimal) else { return nil }
            stripped.remove(at: last)
        default:
            return nil
        }
        guard stripped == raw || singleEdit(Array(stripped), of: Array(raw)) != nil, isClean(stripped, style: style) else { return nil }
        return limited(stripped)
    }

    private static func limited(_ text: String) -> String { String(text.prefix(maximumLength)) }

    private static func isDigit(_ character: Character) -> Bool { ("0"..."9").contains(character) }

    /// `new` difere de `old` por um caractere inserido, apagado ou trocado: o que veio antes, o inserido (se houve) e o
    /// que veio depois. `nil` quando a diferenca e maior (texto colado) ou nao ha diferenca.
    static func singleEdit(_ new: [Character], of old: [Character]) -> (prefix: [Character], inserted: Character?, suffix: [Character])? {
        guard new != old else { return nil }
        var start = 0
        while start < min(new.count, old.count), new[start] == old[start] { start += 1 }
        var endNew = new.count, endOld = old.count
        while endNew > start, endOld > start, new[endNew - 1] == old[endOld - 1] {
            endNew -= 1
            endOld -= 1
        }
        guard endNew - start <= 1, endOld - start <= 1 else { return nil }
        return (Array(new[..<start]), endNew - start == 1 ? new[start] : nil, Array(new[endNew...]))
    }
}

/// Texto da revisao da troca. Valores exatos pelo `EVMText`; preco e percentual com
/// casas limitadas e o sinal "≈" quando arredondam.
public enum TradeText {
    /// Uma taxa em bps como porcentagem curta, no separador do idioma: 200 = "2%", 250 = "2,5%".
    public static func feePercent(_ bps: UInt32) -> String { percent(bps: bps) }

    /// Uma autorizacao que ja existe: o valor, ou "ilimitada" a partir de 2^255 (o `uint256.max` e quem soma por cima dele).
    public static func allowance(_ value: BigUInt, _ asset: TradeAsset) -> String {
        value >= BigUInt.power(of: 2, 255) ? kitText("ilimitada") : amount(value, asset)
    }

    /// Um valor exato de token, com o simbolo: "1.500.000\u{00A0}KISHU".
    public static func tokenAmount(_ value: BigUInt, decimals: Int, symbol: String) -> String {
        EVMText.amount(value, decimals: decimals, symbol: symbol)
    }

    static func amount(_ value: BigUInt, _ asset: TradeAsset) -> String {
        EVMText.amount(value, decimals: asset.decimals, symbol: asset.symbol)
    }

    /// `50` bps -> "0,5%".
    static func percent(bps: Int) -> String {
        let negative = bps < 0
        let magnitude = abs(bps)
        let integer = magnitude / 100
        var fraction = String(format: "%02d", magnitude % 100)
        while fraction.hasSuffix("0") { fraction.removeLast() }
        return (negative ? "-" : "") + NumberStyle.current.decimal(String(integer), fraction) + "%"
    }

    static func percent(bps: UInt32) -> String { percent(bps: Int(bps)) }

    /// Numero com as casas cortadas: guarda 2 casas, ou 4 algarismos significativos
    /// quando o numero e menor que 1. Corta, nunca arredonda para cima.
    static func approximate(_ value: BigUInt, decimals: Int) -> (text: String, exact: Bool) {
        let full = EVMText.number(value, decimals: decimals)
        let separator = NumberStyle.current.decimal
        guard let comma = full.range(of: separator) else { return (full, true) }
        let integerPart = full[..<comma.lowerBound]
        let fraction = Array(full[comma.upperBound...])
        let leadingZeros = integerPart == "0" ? fraction.prefix { $0 == "0" }.count : 0
        let keep = integerPart == "0" ? leadingZeros + 4 : 2
        guard fraction.count > keep else { return (full, true) }
        var cut = Array(fraction.prefix(keep))
        while cut.last == "0" { cut.removeLast() }
        return (NumberStyle.current.decimal(integerPart, String(cut)), false)
    }

    /// "1 ETH ≈ 2.692,43 USDC": quanto do vendido custa uma unidade inteira do comprado,
    /// pela troca `amountIn -> out`.
    static func price(amountIn: BigUInt, out: BigUInt, sell: TradeAsset, buy: TradeAsset) -> String {
        guard !out.isZero else { return "-" }
        let perUnit = amountIn * BigUInt.power(of: 10, buy.decimals) / out
        let (text, exact) = approximate(perUnit, decimals: sell.decimals)
        return "1\u{00A0}\(buy.symbol) \(exact ? "=" : "≈") \(text)\u{00A0}\(sell.symbol)"
    }

    /// O preco-alvo da ordem limite `sellAmount -> buyAmount`, no sentido em que a tela o mostrou
    /// (`LimitPriceSide`): na venda, "1 ETH = 2.950 USDT" (o vendido no comprado); na compra, o
    /// comprado no que se paga, com o mesmo numero do campo.
    static func limitPrice(sellAmount: BigUInt, buyAmount: BigUInt, sell: TradeAsset, buy: TradeAsset) -> String {
        switch LimitPriceSide.of(sell: sell, buy: buy) {
        case .sell:
            return price(amountIn: buyAmount, out: sellAmount, sell: buy, buy: sell)
        case .buy:
            guard let perUnit = LimitPriceSide.buyPrice(amountIn: sellAmount, minimumOut: buyAmount,
                                                        sellDecimals: sell.decimals, buyDecimals: buy.decimals) else { return "-" }
            let exact = LimitPriceSide.isExactBuyPrice(perUnit, amountIn: sellAmount, minimumOut: buyAmount,
                                                       sellDecimals: sell.decimals, buyDecimals: buy.decimals)
            let text = EVMText.number(perUnit, decimals: LimitPriceSide.priceScale)
            return "1\u{00A0}\(buy.symbol) \(exact ? "=" : "≈") \(text)\u{00A0}\(sell.symbol)"
        }
    }

    static func shortAddress(_ address: EVMAddress) -> String {
        let text = address.checksummed
        return String(text.prefix(6)) + "…" + String(text.suffix(4))
    }
}
