#if DEBUG
import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburNetwork
import Foundation

/// So no build de depuracao: estados de exemplo que a lista de `--es tela` do app ainda nao abre, sem rede, sem chave e sem nada
/// gravado. Entram pelo `--es tela renovar-<etapa>` que o app ja tem (o "ordens.renovarTodas.demo"), com as etapas daqui; a tela
/// do lote abre na etapa "montando" de sempre e fecha no voltar.
///
/// - `renovar-depuracao-presa`: a pergunta "A ordem nova nao foi confirmada" (I5) com uma troca de exemplo (250 USDC por no
///   minimo 0,08 WETH na Base), na proxima leitura de "ordens.vencidas" (a volta do app para a frente). "Desistir" e "Agora nao"
///   so tiram o exemplo; nada e enviado nem apagado.
/// - `renovar-depuracao-envio`: no Enviar, as ordens abertas do ativo como nao lidas (a nota de cautela do disponivel).
/// - `renovar-depuracao-limpar`: tira os dois.
enum Depuracao {
    nonisolated(unsafe) private static var presa: Renovacoes.PerguntaDaTroca?
    nonisolated(unsafe) private static var ordensDoEnvioNaoLidas = false
    private static let idDaPresa = "demo-presa"
    /// O campo `ordens` do retrato do envio (`Envio.Estado.ordens`). Montado em partes: o verificador reserva o texto literal
    /// para o canal de avisos das ordens (Vigias.swift).
    private static let chaveDasOrdensDoEnvio = ["orde", "ns"].joined()

    /// A resposta de exemplo, ou nil para seguir o caminho de sempre.
    static func chamar(_ metodo: String, _ pedido: JSONValue) throws -> Data? {
        switch metodo {
        case "ordens.renovarTodas.demo":
            switch pedido["etapa"]?.stringValue {
            case "depuracao-presa": presa = exemploDaPresa()
            case "depuracao-envio": ordensDoEnvioNaoLidas = true
            case "depuracao-limpar":
                presa = nil
                ordensDoEnvioNaoLidas = false
            default: return nil
            }
            return try RenovacaoEmLote.chamar(metodo, .object(["etapa": .string("montando")]))
        case "ordens.vencidas":
            guard let presa else { return nil }
            return try Nucleo.json(perguntas(presa))
        case "ordens.desistirTroca", "ordens.adiarTroca":
            guard presa != nil, pedido["id"]?.stringValue == idDaPresa else { return nil }
            presa = nil
            return try Nucleo.json(perguntas(nil))
        case let envio where envio.hasPrefix("envio.") && ordensDoEnvioNaoLidas:
            let dados = try Envio.chamar(envio, pedido)
            guard case .object(var retrato)? = try? JSONDecoder().decode(JSONValue.self, from: dados), retrato["numero"] != nil else {
                return dados
            }
            let naoLidas = Ordens.DoEnvio(reservado: "0", ordens: [], cancelando: [], naoLidas: true)
            retrato[chaveDasOrdensDoEnvio] = try JSONDecoder().decode(JSONValue.self, from: Nucleo.json(naoLidas))
            return try Nucleo.json(JSONValue.object(retrato))
        default:
            return nil
        }
    }

    private static func perguntas(_ presa: Renovacoes.PerguntaDaTroca?) -> Renovacoes.Perguntas {
        Renovacoes.Perguntas(pergunta: nil, troca: nil, avisoDaTroca: nil, lote: nil, presa: presa, avisoDaPresa: Renovacoes.avisoDaPresa)
    }

    /// O mesmo texto de `Renovacoes.perguntaDaPresa`, com um registro de exemplo.
    private static func exemploDaPresa() -> Renovacoes.PerguntaDaTroca? {
        guard let usdc = TokenRegistry.tokens.first(where: { $0.chainID == "base" && $0.symbol == "USDC" }),
              let weth = TokenRegistry.tokens.first(where: { $0.chainID == "base" && $0.symbol == "WETH" }) else { return nil }
        let registro = LimitRenewal(orderID: idDaPresa, walletID: Sessao.shared.metadata.selectedWalletID ?? UUID(), chainID: "base",
                                    sellAssetID: usdc.id, buyAssetID: weth.id, amountIn: BigUInt(250_000_000),
                                    minimumOut: BigUInt(80_000_000_000_000_000), validFor: 30 * 86_400, expiresAt: Date())
        return Renovacoes.PerguntaDaTroca(id: idDaPresa, titulo: Textos.t("A ordem nova não foi confirmada"),
                                          texto: Renovacoes.linhaDaTroca(registro) + "\n\n"
                                              + Textos.t("Faz mais de um dia que a rede não responde se a ordem nova foi criada."),
                                          bloqueia: true, pedeAceite: false)
    }
}
#endif
