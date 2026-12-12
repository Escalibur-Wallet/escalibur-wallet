import EscaliburCore
import Foundation
import Testing

/// O valor digitado ou colado, lido para o inteiro da rede (`NumberStyle.typedAmount`, o leitor dos dois apps).
///
/// Antes o ponto virava virgula onde o decimal e virgula: "1.000" colado no Brasil, onde a tela escreve mil assim, era
/// lido como 1 (pentest final de 07/12/2026). Agora o sinal que nao e o decimal da regiao so vale como milhar bem formado,
/// e o resto e recusado, com a tela pedindo o valor de novo.
@Suite("Valor digitado: decimal da regiao e milhar bem formado")
struct TypedAmountTests {
    static let brazil = NumberStyle.brazil
    static let english = NumberStyle(decimal: ".", groupSeparator: ",")
    static let india = NumberStyle(decimal: ".", groupSeparator: ",", primaryGroup: 3, secondaryGroup: 2)
    static let france = NumberStyle(decimal: ",", groupSeparator: "\u{202F}")
    static let swiss = NumberStyle(decimal: ".", groupSeparator: "’")

    static func units(_ text: String, _ style: NumberStyle, decimals: Int = 2) -> BigUInt? { style.typedAmount(text, decimals: decimals) }

    @Test("Brasil: a virgula e o decimal; o ponto so como milhar bem formado")
    func brazil() {
        let cases: [(String, BigUInt?)] = [
            ("1", 100), ("1,5", 150), ("0,05", 5), (",5", 50), ("5,", 500), ("1000", 100_000), ("1000,5", 100_050),
            // O que a tela escreve, colado de volta.
            ("1.000", 100_000), ("10.000.000", 1_000_000_000), ("1.000,50", 100_050), ("12.345,6", 1_234_560), ("123.456", 12_345_600),
            ("1 000,5", 100_050), ("1.000\u{00A0}", 100_000),
            // O ponto que nao e milhar bem formado: recusa, nunca vira virgula.
            ("1.5", nil), ("0.05", nil), ("0.050", nil), ("0.500", nil), ("1.00", nil), ("1.0000", nil), ("1000.000", nil),
            ("1.000.00", nil), ("1..000", nil), (".5", nil), ("1.", nil), (".000", nil), ("01.000", nil), ("1.000.", nil),
            // Milhar depois do decimal, dois decimais, casas demais, lixo.
            ("1,000.5", nil), ("1,5,0", nil), ("1,555", nil), ("1,5.000", nil), ("", nil), (",", nil), ("abc", nil), ("1e3", nil),
            ("-1", nil), ("+1", nil), ("١٢٣", nil), ("1’000", nil),
        ]
        for (text, expected) in cases { #expect(Self.units(text, Self.brazil) == expected, "\(text)") }
    }

    @Test("Ingles: o espelho; a virgula so como milhar bem formado")
    func english() {
        let cases: [(String, BigUInt?)] = [
            ("1", 100), ("1.5", 150), ("0.05", 5), (".5", 50), ("5.", 500), ("1000.5", 100_050),
            ("1,000", 100_000), ("10,000,000", 1_000_000_000), ("1,000.50", 100_050), ("123,456", 12_345_600),
            ("1,5", nil), ("0,05", nil), ("0,050", nil), ("1,00", nil), ("1,0000", nil), ("1.000,5", nil), ("1,000,00", nil),
            ("1.5.0", nil), ("1.555", nil), ("", nil), (".", nil),
        ]
        for (text, expected) in cases { #expect(Self.units(text, Self.english) == expected, "\(text)") }
    }

    /// O estilo da India: agrupa 3 e depois 2, e o que a tela escreve e o que o leitor le.
    static func expectIndia(_ style: NumberStyle, _ label: String) {
        #expect(style.primaryGroup == 3 && style.secondaryGroup == 2, "\(label)")
        #expect(style.decimal == "." && style.groupSeparator == ",", "\(label)")
        #expect(style.group("100000") == "1,00,000" && style.group("10000000") == "1,00,00,000" && style.group("1000") == "1,000", "\(label)")
        #expect(style.group("999") == "999" && style.group("12345") == "12,345", "\(label)")
        // Ida e volta: o agrupado colado de volta e o mesmo numero; o agrupamento de fora da India e recusado.
        for digits in ["1000", "12345", "100000", "1234567", "10000000", "123456789012"] {
            #expect(style.typedAmount(style.group(digits), decimals: 0) == BigUInt(decimal: digits), "\(label) \(digits)")
        }
        #expect(style.typedAmount("100,000", decimals: 0) == nil && style.typedAmount("1,00,000", decimals: 0) == BigUInt(100_000), "\(label)")
        #expect(style.typedAmount("1,00,000.5", decimals: 1) == BigUInt(1_000_005), "\(label)")
    }

    /// Cada caminho com o seu teste (10/12/2026). No emulador, o `NumberStyle(locale:)` pela Foundation de fora da Apple dava o
    /// "." e a "," da India, mas grupos de 3 e 3. Esse caminho e so do iOS (`Fmt.adoptRegion`, Format.swift). O nucleo do
    /// Android nunca le a regiao pela Foundation: o Kotlin manda na abertura os separadores e os tamanhos dos grupos do ICU do
    /// sistema (`Formato.grupoPrimario` e `grupoSecundario`, do android.icu; `Raiz.kt`), e o nucleo monta o estilo com eles
    /// (`Nucleo.swift`, "iniciar", `numeros`), os mesmos do leitor do Kotlin (`Formato.lerQuantidade`).
    @Test("B7: a India do sistema (en_IN, hi_IN) agrupa 3 e depois 2, e o que a tela escreve e o que o leitor le")
    func indiaFromLocale() {
        for identifier in ["en_IN", "hi_IN@numbers=latn"] {
            let style = NumberStyle(locale: Locale(identifier: identifier))
            // Em toda plataforma: os separadores da India, e o tamanho dos grupos nunca muda o valor. O que o leitor aceita e o
            // numero escrito sem o separador de milhar; o resto e recusado. So trocar o decimal pelo milhar mudaria o valor.
            #expect(style.decimal == "." && style.groupSeparator == ",", "\(identifier)")
            for text in ["1,00,000", "100,000", "1,000", "12,345", "1,00,00,000", "10,000,000", "1,00,000.5", "100,000.5", "1,0,0"] {
                guard let read = style.typedAmount(text, decimals: 1) else { continue }
                let parts = text.replacingOccurrences(of: ",", with: "").split(separator: ".", omittingEmptySubsequences: false)
                #expect(read == BigUInt(decimal: String(parts[0]) + (parts.count == 2 ? String(parts[1]) : "0")), "\(identifier) \(text)")
            }
            for digits in ["1000", "12345", "100000", "1234567", "10000000", "123456789012"] {
                #expect(style.typedAmount(style.group(digits), decimals: 0) == BigUInt(decimal: digits), "\(identifier) \(digits)")
            }
            #if canImport(Darwin)
            // O caminho do iOS: a Foundation da Apple traz o 3 e 2 da India.
            Self.expectIndia(style, identifier)
            #endif
        }
        // O caminho do Android, em toda plataforma: o estilo como o nucleo o monta com o que o Kotlin manda. O ICU do Android
        // diz 3 e 2 em en_IN e hi_IN com algarismos latinos; fora da India, 3 e 3 (um secundario 0 o Kotlin troca pelo primario).
        Self.expectIndia(NumberStyle(decimal: ".", groupSeparator: ",", primaryGroup: 3, secondaryGroup: 2, dateFormat: "dd/MM/yyyy, HH:mm"), "android")
        let us = NumberStyle(decimal: ".", groupSeparator: ",", primaryGroup: 3, secondaryGroup: 3, dateFormat: "MM/dd/yyyy, HH:mm")
        #expect(us.group("100000") == "100,000" && us.typedAmount("1,00,000", decimals: 0) == nil && us.typedAmount("100,000", decimals: 0) == 100_000)
        // Fora da India nada muda.
        #expect(NumberStyle(locale: Locale(identifier: "en_US")).group("100000") == "100,000")
        #expect(NumberStyle(locale: Locale(identifier: "pt_BR")).group("100000") == "100.000")
    }

    @Test("Outras regioes: os grupos da India (3 e 2); milhar que nao e ponto nem virgula nao e digitado")
    func others() {
        #expect(Self.units("1,00,000.5", Self.india) == 10_000_050)
        #expect(Self.units("10,00,000", Self.india) == 100_000_000)
        #expect(Self.units("1,000", Self.india) == 100_000)
        #expect(Self.units("100,000", Self.india) == nil)
        #expect(Self.units("1,000,000", Self.india) == nil)
        // Franca: decimal virgula, milhar espaco estreito (sai como espaco); o ponto nao e o milhar de la.
        #expect(Self.units("1\u{202F}000,5", Self.france) == 100_050)
        #expect(Self.units("1.000", Self.france) == nil)
        #expect(Self.units("1.5", Self.france) == nil)
        // Suica: o apostrofo nao e aceito, e a virgula tambem nao.
        #expect(Self.units("1’000.5", Self.swiss) == nil)
        #expect(Self.units("1,000", Self.swiss) == nil)
        #expect(Self.units("1000.5", Self.swiss) == 100_050)
    }

    @Test("Casas da rede: 8 do bitcoin, 18 do ether, zero casas; nunca arredonda")
    func decimals() {
        #expect(Self.units("0,00000001", Self.brazil, decimals: 8) == 1)
        #expect(Self.units("0,000000001", Self.brazil, decimals: 8) == nil)
        #expect(Self.units("1.000,000000000000000001", Self.brazil, decimals: 18) == BigUInt(decimal: "1000000000000000000001"))
        #expect(Self.units("1.000", Self.brazil, decimals: 0) == 1_000)
        #expect(Self.units("1,0", Self.brazil, decimals: 0) == nil)
        #expect(Self.units("0", Self.brazil, decimals: 8) == 0)
        #expect(Self.units("0,0", Self.brazil, decimals: 8) == 0)
    }

    @Test("O que a tela agrupa volta igual: todo inteiro agrupado pela regiao e lido como o mesmo numero")
    func roundTrip() {
        for style in [Self.brazil, Self.english, Self.india] {
            for digits in ["1", "12", "123", "1234", "12345", "123456", "1234567", "100000000", "999999999999"] {
                #expect(style.typedAmount(style.group(digits), decimals: 0) == BigUInt(decimal: digits), "\(digits)")
                #expect(style.typedAmount(style.group(digits) + style.decimal + "5", decimals: 1) == BigUInt(decimal: digits + "5"), "\(digits)")
            }
        }
    }
}
