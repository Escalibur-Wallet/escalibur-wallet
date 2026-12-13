@testable import EscaliburChains
import EscaliburCore
import Foundation
import Testing

/// O campo de numero da troca, da ordem limite e da ponte, e o leitor unico por tras dele (pentest final de 07/12/2026).
///
/// Antes havia tres leitores: o valor da troca pelo `NumberStyle.typedAmount`, o preco da ordem limite por
/// `Double(texto.replacing(",", "."))` em quatro pontos, e o valor da ponte pelo `TradeDecimal`. Com o preco "3.000" no
/// Brasil, o minimo da ordem era 3.000 e "Voce recebe" mostrava 3; na ponte, "1.000" valia 1. Agora todos passam pelo
/// `typedAmount`, e o campo mostra o que o leitor le.
@Suite("Campo de numero da troca: um leitor so, e a tela mostra o que ele le")
struct TradeAmountInputTests {
    static let brazil = NumberStyle.brazil
    static let english = NumberStyle(decimal: ".", groupSeparator: ",")
    static let france = NumberStyle(decimal: ",", groupSeparator: "\u{202F}")

    /// O que o dono digita, tecla a tecla, num campo que mostra o milhar (iOS) ou nao (Android).
    static func typing(_ keys: String, grouped: Bool, style: NumberStyle) -> String {
        var raw = ""
        for key in keys {
            let field = grouped ? TradeAmountInput.shown(raw, style: style) : raw
            raw = TradeAmountInput.edited(field + String(key), from: raw, grouped: grouped, style: style)
        }
        return raw
    }

    @Test("Digitando: o separador tocado vira o decimal da regiao, nos dois apps", arguments: [true, false])
    func typedSeparatorBecomesRegionDecimal(grouped: Bool) {
        // O teclado que so tem "." no Brasil escreve ",".
        #expect(Self.typing("1.5", grouped: grouped, style: Self.brazil) == "1,5")
        #expect(Self.typing("1,5", grouped: grouped, style: Self.brazil) == "1,5")
        #expect(Self.typing("1,5", grouped: grouped, style: Self.english) == "1.5")
        #expect(Self.typing("1.5", grouped: grouped, style: Self.english) == "1.5")
        // Mil se digita "1000": o milhar e da tela. O segundo separador nao faz nada.
        #expect(Self.typing("1000", grouped: grouped, style: Self.brazil) == "1000")
        #expect(Self.typing("1.000", grouped: grouped, style: Self.brazil) == "1,000")
        #expect(Self.typing("1,5,5", grouped: grouped, style: Self.brazil) == "1,55")
        #expect(Self.typing("12345678,9", grouped: grouped, style: Self.brazil) == "12345678,9")
        #expect(Self.typing(",5", grouped: grouped, style: Self.brazil) == ",5")
        #expect(Self.typing("12a3", grouped: grouped, style: Self.brazil) == "123")
    }

    @Test("A tela mostra o milhar da regiao enquanto digita, e o leitor le o mesmo valor do texto guardado e do mostrado")
    func shownIsWhatTheReaderReads() {
        #expect(TradeAmountInput.shown("10000000,5", style: Self.brazil) == "10.000.000,5")
        #expect(TradeAmountInput.shown("10000000.5", style: Self.english) == "10,000,000.5")
        #expect(TradeAmountInput.shown("1000", style: Self.france) == "1\u{202F}000")
        #expect(TradeAmountInput.shown("999", style: Self.brazil) == "999")
        #expect(TradeAmountInput.shown("", style: Self.brazil) == "")
        // O texto que o leitor nao entende aparece como veio.
        #expect(TradeAmountInput.shown("1.5", style: Self.brazil) == "1.5")
        for raw in ["1000", "10000000,5", "0,05", "3000", "1234567"] {
            let shown = TradeAmountInput.shown(raw, style: Self.brazil)
            #expect(Self.brazil.typedAmount(shown, decimals: 18) == Self.brazil.typedAmount(raw, decimals: 18))
        }
    }

    @Test("Colando: o leitor decide. \"1.000\" no Brasil e mil e aparece \"1.000\"; \"1.5\" fica como veio, em erro, sem adivinhar", arguments: [true, false])
    func pasted(grouped: Bool) {
        let brazil = Self.brazil
        let thousand = TradeAmountInput.edited("1.000", from: "", grouped: grouped, style: brazil)
        #expect(thousand == "1000" && TradeAmountInput.shown(thousand, style: brazil) == "1.000")
        #expect(brazil.typedAmount(thousand, decimals: 6) == BigUInt(1_000_000_000))
        #expect(TradeAmountInput.edited("1.000,50", from: "", grouped: grouped, style: brazil) == "1000,50")
        #expect(TradeAmountInput.edited(" 10.000.000 ", from: "7", grouped: grouped, style: brazil) == "10000000")
        #expect(TradeAmountInput.edited("0,05", from: "", grouped: grouped, style: brazil) == "0,05")
        // Recusado: fica o texto, e o leitor continua recusando.
        for refused in ["1.5", "1.0000", "1,5,5", "abc", "1.000.00", "10.5", "1.05", "0.5.5", "0.5,5"] {
            let kept = TradeAmountInput.edited(refused, from: "", grouped: grouped, style: brazil)
            #expect(kept == refused)
            #expect(brazil.typedAmount(kept, decimals: 18) == nil)
            #expect(TradeAmountInput.shown(kept, style: brazil) == refused)
        }
        // Em ingles, o espelho.
        #expect(TradeAmountInput.edited("1,000.50", from: "", grouped: grouped, style: Self.english) == "1000.50")
        #expect(TradeAmountInput.edited("1,5", from: "", grouped: grouped, style: Self.english) == "1,5")
        #expect(Self.english.typedAmount("1,5", decimals: 18) == nil)
        // Colado por cima de um texto recusado: o leitor decide de novo; e digitar nele nao arranca caractere nenhum.
        #expect(TradeAmountInput.edited("2,5", from: "1.5", grouped: grouped, style: brazil) == "2,5")
        #expect(TradeAmountInput.edited("1.50", from: "1.5", grouped: grouped, style: brazil) == "1.50")
        #expect(TradeAmountInput.edited("1.500", from: "1.50", grouped: grouped, style: brazil) == "1500")
    }

    @Test("Colando o preco de um site: o outro sinal depois de nada ou so de zeros so pode ser decimal, e vira o da regiao", arguments: [true, false])
    func pastedLeadingZeroDecimal(grouped: Bool) {
        let brazil = Self.brazil, english = Self.english
        // (colado, guardado no Brasil): antes ficava como veio, com o campo em erro e o botao morto.
        let table: [(String, String)] = [
            ("0.05", "0,05"), (".5", ",5"), ("0.0000000002", "0,0000000002"), ("00.1", "00,1"), ("0.050", "0,050"),
            (" 0.05 ", "0,05"), ("0.", "0,"),
        ]
        for (pasted, kept) in table {
            let raw = TradeAmountInput.edited(pasted, from: "", grouped: grouped, style: brazil)
            #expect(raw == kept, "\(pasted)")
            #expect(TradeAmountInput.isClean(raw, style: brazil))
            #expect(brazil.typedAmount(raw, decimals: 36) != nil)
        }
        #expect(brazil.typedAmount(TradeAmountInput.edited("0.0000000002", from: "", grouped: grouped, style: brazil), decimals: 36)
                == BigUInt(2) * BigUInt.power(of: 10, 26))
        // Ambiguos, como antes: "1.000" e mil, e "1.5" continua recusado, sem adivinhar.
        #expect(TradeAmountInput.edited("1.000", from: "", grouped: grouped, style: brazil) == "1000")
        #expect(TradeAmountInput.edited("1.5", from: "", grouped: grouped, style: brazil) == "1.5")
        #expect(TradeAmountInput.edited("10.05", from: "", grouped: grouped, style: brazil) == "10.05")
        // Dois sinais, ou ja com o decimal da regiao: nada muda.
        #expect(TradeAmountInput.edited("0.0.5", from: "", grouped: grouped, style: brazil) == "0.0.5")
        #expect(TradeAmountInput.edited("0.5,1", from: "", grouped: grouped, style: brazil) == "0.5,1")
        // O espelho em ingles.
        #expect(TradeAmountInput.edited(",5", from: "", grouped: grouped, style: english) == ".5")
        #expect(TradeAmountInput.edited("0,05", from: "", grouped: grouped, style: english) == "0.05")
        #expect(TradeAmountInput.edited("1,5", from: "", grouped: grouped, style: english) == "1,5")
        #expect(TradeAmountInput.edited("1,000", from: "", grouped: grouped, style: english) == "1000")
        // Na Franca (milhar com espaco estreito), o ponto depois de zeros tambem so pode ser decimal.
        #expect(TradeAmountInput.edited("0.05", from: "", grouped: grouped, style: Self.france) == "0,05")
    }

    @Test("A linha de erro do campo: o separador da regiao quando o leitor nao entende, as casas quando sobram, nada quando le")
    func fieldNote() {
        let brazil = Self.brazil, english = Self.english
        #expect(TradeAmountInput.fieldNote("", decimals: 6, style: brazil) == nil)
        #expect(TradeAmountInput.fieldNote("1,5", decimals: 6, style: brazil) == nil)
        #expect(TradeAmountInput.fieldNote("1.000", decimals: 6, style: brazil) == nil)
        #expect(TradeAmountInput.fieldNote("1.5", decimals: 6, style: brazil) == "Não entendi este número. Use vírgula nas casas decimais.")
        #expect(TradeAmountInput.fieldNote("abc", decimals: 6, style: brazil) == "Não entendi este número. Use vírgula nas casas decimais.")
        #expect(TradeAmountInput.fieldNote("1,5", decimals: 6, style: english) == "Não entendi este número. Use ponto nas casas decimais.")
        #expect(TradeAmountInput.fieldNote("0,1234567", decimals: 6, style: brazil) == "Casas decimais demais. Este campo aceita até 6.")
    }

    @Test("Editando no meio do campo com milhar (iOS): apagar e inserir algarismos mantem o valor limpo")
    func editingGroupedField() {
        let brazil = Self.brazil
        // "12.345" na tela; apaga o 5.
        #expect(TradeAmountInput.edited("12.34", from: "12345", grouped: true, style: brazil) == "1234")
        // Apagar o ponto do milhar nao muda o valor.
        #expect(TradeAmountInput.edited("12345", from: "12345", grouped: true, style: brazil) == "12345")
        // Um 9 no meio.
        #expect(TradeAmountInput.edited("12.9345", from: "12345", grouped: true, style: brazil) == "129345")
        // A virgula tocada no meio: o decimal entra ali.
        #expect(TradeAmountInput.edited("12.3,45", from: "12345", grouped: true, style: brazil) == "123,45")
        #expect(TradeAmountInput.edited("12.3.45", from: "12345", grouped: true, style: brazil) == "123,45")
        // Apagar tudo.
        #expect(TradeAmountInput.edited("", from: "5", grouped: true, style: brazil) == "")
    }

    @Test("O preco da ordem limite pelo leitor unico, com as 36 casas do preco: \"3.000\" no Brasil e tres mil no minimo e no \"Voce recebe\"")
    func limitPriceReader() throws {
        let brazil = Self.brazil
        let scale = LimitPriceSide.priceScale
        let unit = BigUInt.power(of: 10, scale)
        #expect(brazil.typedAmount("3.000", decimals: scale) == BigUInt(3_000) * unit)
        #expect(brazil.typedAmount("3000", decimals: scale) == BigUInt(3_000) * unit)
        #expect(brazil.typedAmount("3000,5", decimals: scale) == BigUInt(30_005) * unit / BigUInt(10))
        #expect(brazil.typedAmount("0,00042", decimals: scale) == BigUInt(42) * BigUInt.power(of: 10, scale - 5))
        #expect(brazil.typedAmount("3.5", decimals: scale) == nil)
        #expect(Self.english.typedAmount("3,000", decimals: scale) == BigUInt(3_000) * unit)
        #expect(Self.english.typedAmount("3,5", decimals: scale) == nil)

        // Vender 1 ETH (18 casas) a "3.000" USDC (6 casas): o minimo e 3.000 USDC, e e ele que a tela mostra.
        let price = try #require(brazil.typedAmount("3.000", decimals: scale))
        let oneEther = BigUInt.power(of: 10, 18)
        #expect(LimitPriceSide.sell.minimumOut(amountIn: oneEther, price: price, sellDecimals: 18, buyDecimals: 6) == BigUInt(3_000_000_000))
        // O recebido digitado puxa o valor vendido, do mesmo preco: 3.000 USDC a 3.000 pede 1 ETH (antes, 1.000 ETH).
        #expect(LimitPriceSide.sellAmountIn(minimumOut: BigUInt(3_000_000_000), price: price, sellDecimals: 18, buyDecimals: 6) == oneEther)
    }

    @Test("Quanto vender para o recebido digitado: para cima, e o minimo que o valor achado leva nunca fica abaixo do recebido")
    func sellAmountRoundsUp() throws {
        let scale = LimitPriceSide.priceScale
        // Preco 0,333333 (6 casas no vendido e no comprado), recebido 1.000000.
        let price = try #require(Self.brazil.typedAmount("0,333333", decimals: scale))
        let amount = try #require(LimitPriceSide.sellAmountIn(minimumOut: 1_000_000, price: price, sellDecimals: 6, buyDecimals: 6))
        #expect(amount == BigUInt(3_000_004))
        let minimum = try #require(LimitPriceSide.sell.minimumOut(amountIn: amount, price: price, sellDecimals: 6, buyDecimals: 6))
        #expect(minimum >= BigUInt(1_000_000))
        let below = try #require(LimitPriceSide.sell.minimumOut(amountIn: amount - 1, price: price, sellDecimals: 6, buyDecimals: 6))
        #expect(below < BigUInt(1_000_000))
        #expect(LimitPriceSide.sellAmountIn(minimumOut: 0, price: price, sellDecimals: 6, buyDecimals: 6) == nil)
        #expect(LimitPriceSide.sellAmountIn(minimumOut: 1, price: 0, sellDecimals: 6, buyDecimals: 6) == nil)
    }

    @Test("O valor da ponte pelo leitor unico: \"1.000\" no Brasil e mil USDC (antes, 1); \"1.5\" e recusado")
    func bridgeAmountReader() {
        let brazil = Self.brazil
        #expect(brazil.typedAmount("1.000", decimals: 6) == BigUInt(1_000_000_000))
        #expect(brazil.typedAmount("1000", decimals: 6) == BigUInt(1_000_000_000))
        #expect(brazil.typedAmount("1,5", decimals: 6) == BigUInt(1_500_000))
        #expect(brazil.typedAmount("1.5", decimals: 6) == nil)
        #expect(brazil.typedAmount("0,1234567", decimals: 6) == nil)
        // O leitor de antes da ponte: "1.000" valia 1.
        #expect(TradeDecimal("1.000").map { $0.mantissa * BigUInt.power(of: 10, 6 - $0.scale) } == BigUInt(1_000_000))
        // BNB: USDC com 18 casas.
        #expect(brazil.typedAmount("1.000", decimals: 18) == BigUInt(1_000) * BigUInt.power(of: 10, 18))
    }

    @Test("Campo com o milhar antigo (a tela ainda nao reagrupou): a tecla continua tecla, nunca 'Use ponto'")
    func staleGroupingIsTyping() {
        let en = Self.english, br = Self.brazil
        // Apagou logo depois de um milhar (o guardado nao mudou, a tela ficou sem ele) e apagou de novo.
        #expect(TradeAmountInput.edited("7925,494,222.008417", from: "72925494222.008417", grouped: true, style: en) == "7925494222.008417")
        // Duas teclas antes de a tela reagrupar.
        #expect(TradeAmountInput.edited("1,23456", from: "12345", grouped: true, style: en) == "123456")
        #expect(TradeAmountInput.edited("1.23456", from: "12345", grouped: true, style: br) == "123456")
        // O segundo decimal, ignorado, ficou na tela.
        #expect(TradeAmountInput.edited("1,234.5.6", from: "1234.5", grouped: true, style: en) == "1234.56")
        #expect(TradeAmountInput.edited("1,234.5.", from: "1234.5", grouped: true, style: en) == "1234.5")
        #expect(TradeAmountInput.fieldNote(TradeAmountInput.edited("1,23456", from: "12345", grouped: true, style: en), decimals: 9, style: en) == nil)
        // O colado de verdade continua indo ao leitor, e o ambiguo continua recusado.
        #expect(TradeAmountInput.edited("1.5", from: "1", grouped: true, style: br) == "1.5")
        #expect(TradeAmountInput.edited("1.5.25", from: "1.5", grouped: true, style: en) == "1.5.25")
        #expect(TradeAmountInput.edited("1.5", from: "", grouped: true, style: br) == "1.5")
        // O Android (sem milhar no campo) nao passa por aqui.
        #expect(TradeAmountInput.edited("1,23456", from: "12345", grouped: false, style: en) == "1,23456")
    }
}
