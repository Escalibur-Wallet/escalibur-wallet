import EscaliburCore
import Foundation

/// O prazo da ponte assinada na Escalibur Cold: encostar, revisar cada pedido (a autorizacao e o deposito), a passphrase so
/// no aparelho e a leitura do QR levam minutos, e a cotacao da quente vale 60 segundos. Antes de transmitir o que voltou
/// assinado, o app confere se o deposito ainda entra como foi revisto; senao, nada sai e o dono monta de novo.
///
/// - Across: o SpokePool aceita o `quoteTimestamp` ate o `depositQuoteTimeBuffer` dele para tras (1 hora nas redes do app) e o
///   `fillDeadline` que a carteira grava e de 2 horas depois da cotacao. A fria transmite ate 40 minutos depois da cotacao, e
///   so com o `fillDeadline` pelo menos 90 minutos a frente (o relayer tem tempo de entregar).
/// - CCTP V2: a queima nao vence, mas o `maxFee` foi calculado da taxa de entao. A fria transmite ate 30 minutos depois da
///   cotacao, e so se a taxa maxima cotada agora para a mesma rota ainda cabe na gravada (senao a transferencia rapida ou o
///   encaminhamento da Circle podem nao sair).
/// - Legacy Mesh (USDT0): o `send` leva a taxa de mensagem da LayerZero em `value`; se ela subiu, a rede reverte e cobra o
///   gas. Ate 30 minutos, e so se a taxa cotada agora ainda cabe na gravada.
public enum BridgeColdWindow {
    public static let acrossQuoteAge: TimeInterval = 40 * 60
    public static let acrossFillMargin: TimeInterval = 90 * 60
    public static let feeQuoteAge: TimeInterval = 30 * 60

    /// O deposito assinado ja nao entra como foi revisto. `fresh`: as cotacoes de agora para o mesmo pedido (nil sem
    /// resposta: so os prazos contam).
    public static func expired(_ quote: ValidatedBridgeQuote, fresh: [ValidatedBridgeQuote]?, now: Date = .now) -> Bool {
        let clock = now.timeIntervalSince1970
        switch quote.call {
        case .across(let transfer):
            return clock > TimeInterval(transfer.quoteTimestamp) + acrossQuoteAge
                || TimeInterval(transfer.fillDeadline) < clock + acrossFillMargin
        case .cctp(let transfer):
            guard now.timeIntervalSince(quote.createdAt) <= feeQuoteAge else { return true }
            guard let current = fresh?.first(where: { $0.route == quote.route }), case .cctp(let latest) = current.call else { return false }
            return latest.maxFee > transfer.maxFee
        case .mesh(let transfer):
            guard now.timeIntervalSince(quote.createdAt) <= feeQuoteAge else { return true }
            guard let current = fresh?.first(where: { $0.route == quote.route }), case .mesh(let latest) = current.call else { return false }
            return latest.nativeFee > transfer.nativeFee
        }
    }
}
