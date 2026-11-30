import EscaliburCore
import Foundation

/// As chaves de API do app (1inch e Alchemy). Nao moram no repositorio (pedido do dono, 29/11/2026): `tools/segredos.py`
/// grava o arquivo delas, embaralhadas, na pasta que o app leva, e o app as entrega aqui na abertura (`configurar`), antes
/// de qualquer leitura da rede. Sem o arquivo (o build de quem audita o codigo), o app roda sem a 1inch e sem a Alchemy.
public enum Segredos {
    private static let trava = NSLock()
    nonisolated(unsafe) private static var chaves: [String: String] = [:]

    public static var oneInch: String? { valor("oneinch") }
    public static var alchemy: String? { valor("alchemy") }

    private static func valor(_ nome: String) -> String? {
        trava.lock(); defer { trava.unlock() }
        return chaves[nome]
    }

    /// O `segredos.json` gravado pelo tools/segredos.py: `{"nome": {"pad": hex, "cifra": hex}}`. So os nomes conhecidos e
    /// so chaves no formato esperado; o resto e ignorado. A primeira chamada que traz alguma chave vale: as seguintes nao
    /// trocam nada, e uma que nao trouxe nenhuma (arquivo ausente ou ilegivel) deixa a proxima valer. No Android chegam duas,
    /// do mesmo arquivo: o `iniciar` da interface e o `vigias.preparar` do processo de fundo, na ordem em que nascerem.
    public static func configurar(_ dados: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: dados) as? [String: [String: String]] else { return }
        var lidas: [String: String] = [:]
        for nome in ["oneinch", "alchemy"] {
            guard let parte = json[nome], let pad = parte["pad"].flatMap(Hex.decode), let cifra = parte["cifra"].flatMap(Hex.decode),
                  pad.count == cifra.count, (16...80).contains(pad.count),
                  let texto = String(bytes: zip(pad, cifra).map { $0 ^ $1 }, encoding: .utf8),
                  texto.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
            else { continue }
            lidas[nome] = texto
        }
        definir(lidas)
    }

    /// Para os testes: chaves de mentira, so para montar os enderecos (nenhuma vai a rede nos testes).
    static func definir(_ lidas: [String: String]) {
        trava.lock(); defer { trava.unlock() }
        if chaves.isEmpty { chaves = lidas }
    }
}
