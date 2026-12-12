import EscaliburCore
import Foundation
import Testing
@testable import EscaliburNetwork

/// Baixo 1 do fecho de 08/12/2026: o bruto da rota da KyberSwap e o `GrossAmountOut` do ultimo salto de cada caminho, somado,
/// e nao o maior numero com esse nome no JSON inteiro.
@Suite("KyberSwap: o bruto da rota vem do ultimo salto")
struct KyberGrossAmountTests {
    static func routes(_ route: String) -> Data {
        Data(#"{"code":0,"data":{"routeSummary":{"amountOut":"90","route":\#(route),"extra":{"GrossAmountOut":"999999"}}}}"#.utf8)
    }

    @Test("Um caminho: so o ultimo salto conta, mesmo com um salto do meio maior (outro token, outras casas)")
    func lastHop() {
        let route = #"[[{"pool":"a","tokenOut":"0x1","extra":{"GrossAmountOut":"5000000000000000000"}},{"pool":"b","tokenOut":"0x2","extra":{"GrossAmountOut":"100"}}]]"#
        #expect(KyberSwapClient.grossAmountOut(Self.routes(route)) == 100)
    }

    @Test("Dois caminhos: a soma dos ultimos saltos; numero JSON ou texto; chaves e colchetes dentro de texto nao confundem")
    func paths() {
        let route = #"[[{"pool":"a ] } , [","extra":{"GrossAmountOut":70}}],[{"extra":{"GrossAmountOut":"900"}},{"note":"x\"]","extra":{"GrossAmountOut":"30"}}]]"#
        #expect(KyberSwapClient.grossAmountOut(Self.routes(route)) == 100)
    }

    @Test("Sem o campo no ultimo salto de algum caminho, sem rota ou com caminho vazio: nada")
    func missing() {
        #expect(KyberSwapClient.grossAmountOut(Self.routes(#"[[{"extra":{"GrossAmountOut":"70"}}],[{"extra":{"GrossAmountOut":"30"}},{"extra":{}}]]"#)) == nil)
        #expect(KyberSwapClient.grossAmountOut(Self.routes("[]")) == nil)
        #expect(KyberSwapClient.grossAmountOut(Self.routes("[[]]")) == nil)
        #expect(KyberSwapClient.grossAmountOut(Data(#"{"data":{"routeSummary":{"extra":{"GrossAmountOut":"5"}}}}"#.utf8)) == nil)
    }
}
