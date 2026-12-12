import Foundation
#if canImport(os)
import os
#endif

/// Texto de interface montado no Kit: linhas e titulos da revisao, recusas, avisos.
///
/// A traducao vem do catalogo do app (`Localizable.xcstrings`), o unico do projeto: no
/// app, o texto sai no idioma do aparelho. Nos testes do Kit, que rodam fora do app, o
/// catalogo nao existe e sai o original em portugues, que e o que os testes conferem.
///
/// So texto compilado passa por aqui. Nada que venha de provedor vira chave de traducao,
/// e o que entra por interpolacao (nome da rede, valor ja formatado) entra como valor.
#if canImport(Darwin)
public func kitText(_ value: String.LocalizationValue) -> String {
    String(localized: value, bundle: .main)
}
#else
/// Android: a mesma chave que a Apple monta para o catalogo (o texto com `%@` no lugar de
/// texto e `%lld` no lugar de inteiro), procurada na traducao que o app instala
/// (`KitText.translate`, lida do mesmo `Localizable.xcstrings`). Sem traducao, o original.
public struct KitText: ExpressibleByStringInterpolation, Sendable {
    public let key: String
    public let arguments: [String]

    public init(stringLiteral value: String) {
        key = value
        arguments = []
    }

    public init(stringInterpolation: Interpolation) {
        key = stringInterpolation.key
        arguments = stringInterpolation.arguments
    }

    public struct Interpolation: StringInterpolationProtocol {
        var key = ""
        var arguments: [String] = []
        public init(literalCapacity: Int, interpolationCount: Int) {}
        public mutating func appendLiteral(_ literal: String) { key += literal.replacingOccurrences(of: "%", with: "%%") }
        // B2 (caca de bugs de 09/12/2026): o marcador de cada tipo vem de `KitTextFormat`, o mesmo que a Apple poe na chave.
        public mutating func appendInterpolation<T>(_ value: T) {
            key += NumberStyle.KitTextFormat.specifier(T.self)
            arguments.append(String(describing: value))
        }
    }

    /// A traducao instalada pelo app: chave do catalogo para o texto no idioma do aparelho.
    public static func install(_ table: [String: String]) { translations.withLock { $0 = table } }
    private static let translations = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    func resolved() -> String {
        let format = Self.translations.withLock { $0[key] } ?? key
        return Self.fill(format, arguments)
    }

    /// Troca os marcadores (`%@`, `%lld`, `%lf`, `%llu`, e os posicionais `%1$@`) pelos
    /// valores, e `%%` por `%`.
    static func fill(_ format: String, _ arguments: [String]) -> String {
        var out = ""
        var next = 0
        var i = format.startIndex
        while i < format.endIndex {
            let c = format[i]
            guard c == "%" else { out.append(c); i = format.index(after: i); continue }
            var j = format.index(after: i)
            if j < format.endIndex, format[j] == "%" { out.append("%"); i = format.index(after: j); continue }
            var position: Int?
            var digits = ""
            while j < format.endIndex, format[j].isNumber { digits.append(format[j]); j = format.index(after: j) }
            if j < format.endIndex, format[j] == "$", let n = Int(digits) { position = n - 1; j = format.index(after: j) } else if !digits.isEmpty { j = format.index(i, offsetBy: 1) }
            while j < format.endIndex, "lh".contains(format[j]) { j = format.index(after: j) }
            guard j < format.endIndex else { break }
            let index = position ?? next
            if position == nil { next += 1 }
            out += index < arguments.count ? arguments[index] : ""
            i = format.index(after: j)
        }
        return out
    }
}

public func kitText(_ value: KitText) -> String { value.resolved() }
#endif

/// Os separadores dos numeros que o Kit e o app escrevem: valores da revisao, taxas,
/// percentuais, saldos.
///
/// O padrao e o do Brasil ("1.234,56"). O app adota o da regiao do aparelho uma vez, ao
/// abrir (`adopt`), e ele fica fixo durante a sessao: a revisao que o planejador monta e
/// a conferencia que o motor faz antes de assinar comparam o mesmo texto, e mudar a regiao
/// no meio nao pode separar um do outro. Os testes do Kit ficam no padrao.
public struct NumberStyle: Sendable, Equatable {
    public let decimal: String
    public let groupSeparator: String
    /// Algarismos no primeiro grupo e nos seguintes: 3 e 3; na India, 3 e 2.
    public let primaryGroup: Int
    public let secondaryGroup: Int
    /// Data e hora com algarismos, na ordem da regiao: "dd/MM/yyyy HH:mm" no Brasil.
    public let dateFormat: String
    public let locale: Locale

    public static let brazil = NumberStyle(decimal: ",", groupSeparator: ".")

    public init(
        decimal: String, groupSeparator: String, primaryGroup: Int = 3, secondaryGroup: Int = 3,
        dateFormat: String = "dd/MM/yyyy HH:mm", locale: Locale = Locale(identifier: "pt_BR")
    ) {
        self.decimal = decimal
        self.groupSeparator = groupSeparator
        self.primaryGroup = max(primaryGroup, 1)
        self.secondaryGroup = max(secondaryGroup, 1)
        self.dateFormat = dateFormat
        self.locale = locale
    }

    /// Os separadores da regiao, sempre com algarismos latinos. Separador vazio, repetido
    /// ou com algarismo dentro nao vale: fica o padrao.
    public init(locale: Locale) {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        let decimal = formatter.decimalSeparator ?? ""
        let grouping = formatter.groupingSeparator ?? ""
        let valid = !decimal.isEmpty && !grouping.isEmpty && decimal != grouping
            && !(decimal + grouping).contains(where: \.isNumber) && decimal.count == 1
        guard valid else {
            self = .brazil
            return
        }
        let primary = formatter.groupingSize > 0 ? formatter.groupingSize : 3
        let secondary = formatter.secondaryGroupingSize > 0 ? formatter.secondaryGroupingSize : primary
        let date = DateFormatter.dateFormat(fromTemplate: "ddMMyyyyjjmm", options: 0, locale: locale) ?? "dd/MM/yyyy HH:mm"
        self.init(
            decimal: decimal, groupSeparator: grouping, primaryGroup: primary, secondaryGroup: secondary,
            dateFormat: date, locale: locale
        )
    }

    private static let state = OSAllocatedUnfairLock(initialState: NumberStyle.brazil)

    /// O estilo da sessao.
    public static var current: NumberStyle { state.withLock { $0 } }

    /// Chamado pelo app ao abrir, antes de qualquer texto ser montado.
    public static func adopt(_ style: NumberStyle) {
        state.withLock { $0 = style }
    }

    /// "1234567" vira "1.234.567". So algarismos entram; outro texto volta como veio.
    public func group(_ digits: some StringProtocol) -> String {
        let text = String(digits)
        guard text.count > primaryGroup, text.allSatisfy(\.isASCIIDigit) else { return text }
        var groups: [Substring] = []
        var end = text.endIndex
        var size = primaryGroup
        while end > text.startIndex {
            let start = text.index(end, offsetBy: -size, limitedBy: text.startIndex) ?? text.startIndex
            groups.append(text[start..<end])
            end = start
            size = secondaryGroup
        }
        return groups.reversed().joined(separator: groupSeparator)
    }

    /// Le o valor digitado ou colado para o inteiro da rede, sem ponto flutuante; `nil` e "nao entendi, digite de novo".
    /// O leitor dos dois apps (`Fmt.parseAmount` no iOS, `Fmt.lerQuantidade` no Android).
    ///
    /// - O separador decimal e so o da regiao, no maximo um. Casas demais sao recusadas, nao arredondadas.
    /// - O outro sinal (o ponto onde o decimal e virgula, a virgula onde e ponto) so vale como separador de milhar, e so se
    ///   for o milhar da regiao e estiver bem formado: grupos do tamanho da regiao (3; na India, 3 e depois 2), o primeiro
    ///   sem zero a esquerda, e nenhum depois do decimal. No Brasil "1.000", "10.000.000" e "1.000,50" sao mil, dez milhoes
    ///   e mil e cinquenta centesimos, como a tela escreve; "1.5", "0.05", "0.050" e "1.0000" sao recusados. Nunca um sinal
    ///   vira o outro: antes o ponto virava virgula, e "1.000" colado no Brasil era lido como 1 (pentest final de
    ///   07/12/2026).
    /// - Espacos (o comum, o que nao quebra e o estreito) saem; qualquer outro caractere recusa. Texto vazio recusa.
    public func typedAmount(_ text: String, decimals: Int) -> BigUInt? {
        let raw = text.filter { !" \u{00A0}\u{202F}\u{2009}".contains($0) }
        guard !raw.isEmpty, decimals >= 0 else { return nil }
        let parts = raw.components(separatedBy: decimal)
        guard parts.count <= 2 else { return nil }
        let fraction = parts.count == 2 ? parts[1] : ""
        guard fraction.count <= decimals, fraction.allSatisfy(\.isASCIIDigit) else { return nil }
        var whole = parts[0]
        if !whole.allSatisfy(\.isASCIIDigit) {
            // So o milhar da regiao, e so "." ou ",": o apostrofo e os outros nao sao digitados em valor.
            guard groupSeparator == "." || groupSeparator == ",", groupSeparator != decimal else { return nil }
            let groups = whole.components(separatedBy: groupSeparator)
            guard groups.count >= 2, let first = groups.first, let last = groups.last,
                  groups.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCIIDigit) }),
                  first.count <= secondaryGroup, first.first != "0", last.count == primaryGroup,
                  groups.dropFirst().dropLast().allSatisfy({ $0.count == secondaryGroup })
            else { return nil }
            whole = groups.joined()
        }
        guard !(whole.isEmpty && fraction.isEmpty) else { return nil }
        let digits = (whole + fraction + String(repeating: "0", count: decimals - fraction.count)).drop { $0 == "0" }
        return BigUInt(decimal: digits.isEmpty ? "0" : String(digits))
    }

    /// Data e hora em UTC, com "UTC" escrito: prazo de ordem e de cotacao, que vale igual
    /// em qualquer fuso.
    public func utcStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = dateFormat
        return formatter.string(from: date) + " UTC"
    }

    /// Inteiro e fracao ja em algarismos: "12" e "5" viram "12,5". Sem fracao, so o inteiro.
    public func decimal(_ integer: some StringProtocol, _ fraction: some StringProtocol) -> String {
        fraction.isEmpty ? String(integer) : String(integer) + decimal + String(fraction)
    }

    /// O marcador que o compilador da Apple poe na chave do catalogo para cada tipo interpolado num texto traduzivel
    /// (`String.LocalizationValue`, conferido com `swiftc -emit-localized-strings`): o `KitText` do Android monta a mesma chave
    /// com ele. B2 (caca de bugs de 09/12/2026): sem os inteiros de largura fixa, `UInt32` e `UInt64` viravam `%@`, a chave nao
    /// casava com a do catalogo (`%u`, `%llu`), e o texto saia em portugues em todos os idiomas. Compilado tambem na Apple, para
    /// os testes do Kit conferirem as chaves contra o catalogo. Fica dentro do `NumberStyle` porque o inventario dos nomes de
    /// topo do EscaliburCore e travado (`tools/verificar.sh`, o sorteio da frase): um nome de topo novo pararia a regra.
    enum KitTextFormat {
        static func specifier<T>(_ type: T.Type) -> String {
            switch ObjectIdentifier(type) {
            case ObjectIdentifier(Int.self), ObjectIdentifier(Int64.self): return "%lld"
            case ObjectIdentifier(Int8.self), ObjectIdentifier(Int16.self), ObjectIdentifier(Int32.self): return "%d"
            case ObjectIdentifier(UInt.self), ObjectIdentifier(UInt64.self): return "%llu"
            case ObjectIdentifier(UInt8.self), ObjectIdentifier(UInt16.self), ObjectIdentifier(UInt32.self): return "%u"
            case ObjectIdentifier(Double.self): return "%lf"
            case ObjectIdentifier(Float.self): return "%f"
            default: return "%@"
            }
        }
        // A chave montada como o `KitText` do Android monta, para os testes no Mac, fica no alvo de testes
        // (`KitTextKeyTests.CatalogKey`): aqui, a conformidade a `ExpressibleByStringInterpolation` trazia ao binario do Mac
        // cinco simbolos de fora novos (simbolos.lock), so para os testes.
    }
}

private extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}
