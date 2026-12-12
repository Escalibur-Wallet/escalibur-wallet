import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation

/// Tudo que o motor da NEAR diz ao dono.
///
/// Os erros saem sempre como `SendEngineError.message`, em portugues, sem travessao e
/// sem nada que venha de fora: nem texto de provedor, nem conta, nem valor
/// (docs/seguranca.md §5.6). As notas podem trazer valores: sao a conta do proprio dono,
/// montada aqui.
enum NEAREngineText {
    // MARK: Erros

    static func userError(_ error: Error) -> Error {
        switch error {
        case is CancellationError, is SendEngineError: return error
        case let error as NEARPlanError: return SendEngineError.message(planner(error))
        case ReaderError.wrongNetwork: return SendEngineError.message(wrongNetwork)
        default: return NetworkFailureText.error(error)
        }
    }

    /// Erro depois de os bytes assinados terem saido: so a recusa explicita dos nos
    /// garante que nada saiu. O resto manda conferir a Atividade antes de repetir.
    static func broadcastError(_ error: Error) -> SendEngineError {
        switch error {
        case ReaderError.broadcastMismatch: return .message(answerMismatch)
        case ReaderError.broadcastRejected(let reason, _): return .message(rejected(reason))
        // Um recusou e outro ficou em silencio: o motivo aparece, sem dizer que nada saiu (revisao de 08/12/2026, B8).
        case let error as BroadcastUnanswered: return .message(BroadcastUnansweredText.text(error.reason))
        default: return .message(broadcastUnconfirmed)
        }
    }

    static func planner(_ error: NEARPlanError) -> String {
        switch error {
        case .invalidPath, .keyMismatch:
            return keyMismatch
        case .invalidDestination(let problem):
            return address(problem)
        case .destinationIsSelf:
            return kitText("O destino é a própria conta.")
        case .destinationMissing:
            return namedMissing
        case .zeroAmount:
            return kitText("Informe um valor maior que zero.")
        case .wrongNetwork:
            return wrongNetwork
        case .keyNotFullAccess:
            return keyNotOnAccount
        case .nonceNotReady:
            return kitText("Esta conta acabou de mudar na rede. Tente de novo em alguns segundos.")
        case .feeAboveCeiling, .missingGasPrice:
            return kitText("A taxa calculada pela rede está fora do normal. Nada foi montado. Tente de novo em instantes.")
        case .insufficientBalance:
            return insufficient
        case .amountTooLarge:
            return kitText("Valor acima do que a rede NEAR aceita numa transferência.")
        }
    }

    static func address(_ problem: Address.Problem) -> String {
        switch problem {
        case .empty:
            return kitText("Informe a conta de destino.")
        case .otherNetwork(let chain):
            return kitText("Este endereço é da rede \(chain.name). Para NEAR, use uma conta NEAR: os 64 caracteres da conta implícita ou um nome como alice.near.")
        case .unsupportedType:
            return kitText("Este tipo de conta NEAR ainda não recebe envios pela Escalibur. Peça a conta implícita, de 64 caracteres, ou um nome como alice.near.")
        case .badChecksum, .malformed:
            return kitText("Conta NEAR inválida. Ela tem 64 caracteres de 0 a 9 e de a até f, ou é um nome como alice.near, só com letras minúsculas. Confira se copiou inteira.")
        }
    }

    static func rejected(_ reason: BroadcastRejection) -> String {
        switch reason {
        case .expired: return kitText("O envio venceu antes de chegar à rede. Nada saiu da conta. Revise e envie de novo.")
        case .insufficientFunds: return kitText("A rede NEAR recusou o envio por saldo insuficiente para o valor e a taxa. Nada saiu da conta.")
        case .invalidSignature: return kitText("A rede NEAR recusou a assinatura. Nada saiu da conta.")
        // InvalidNonce nao prova que nada saiu. No reenvio por "Transmitir de novo", o no procura a propria transacao e, se
        // acha, devolve o resultado dela; se nao acha mais (historico ja podado pelo no), volta InvalidNonce. Outra
        // transacao com o mesmo numero tambem volta assim. A tela manda conferir antes de enviar de novo.
        case .nonceTooLow: return nonceUsed
        case .nonceTooHigh:
            return kitText("Outra transação desta conta entrou antes. Nada saiu por esta. Confira a Atividade e envie de novo.")
        case .alreadyKnown, .underpriced, .wrongNetwork, .other:
            return kitText("A rede NEAR recusou o envio. Nada saiu da conta.")
        }
    }

    static let insufficient = kitText("Saldo de NEAR insuficiente para este valor com a reserva da taxa da rede.")
    static let keyMismatch = kitText("A chave desta conta não confere com a conta NEAR. Nada foi montado.")
    static let unsupportedAsset = kitText("Por enquanto, a Escalibur envia só NEAR na rede NEAR.")
    static let wrongNetwork = kitText("Um provedor respondeu de outra rede. Por segurança, nada foi montado. Tente de novo em instantes.")
    static let namedMissing = kitText("Esta conta não existe na rede NEAR, conferido em dois provedores. Confira o nome com quem vai receber. Nada foi montado.")
    static let accountMissing = kitText("Esta conta ainda não existe na rede NEAR. Ela passa a existir quando receber o primeiro NEAR.")
    static let keyNotOnAccount = kitText("A chave desta carteira não pode mover esta conta NEAR: ela foi removida da conta ou só chama contratos. Nada foi montado.")
    static let planMismatch = kitText("O envio montado não confere com o destino pedido. Nada foi assinado.")
    /// O registro dos envios sem resposta, com o numero da chave ja usado: a mesma frase da Polkadot, traduzida uma vez.
    static let nonceUsed = kitText("Não deu para confirmar este envio, mas a conta já usou o número dele na rede: ele pode ter saído. Confira a Atividade antes de enviar de novo.")
    static let notOurTransaction = kitText("A transação assinada não confere com a que foi montada. Nada foi transmitido.")
    static let answerMismatch = kitText("A resposta da rede não confere com a transação assinada. Confira a Atividade antes de enviar de novo.")
    static let broadcastUnconfirmed = kitText("Não foi possível confirmar a transmissão. Confira a Atividade antes de enviar de novo.")
    static let historyFailure = kitText("Não foi possível ler o histórico da NEAR agora.")

    // MARK: Acompanhamento

    static let confirmed = kitText("Confirmado num bloco final da rede NEAR.")

    static func failure(_ code: String) -> String {
        switch code {
        case "expired":
            return kitText("O envio venceu sem entrar na rede. Nada saiu da conta.")
        default:
            return kitText("A transação entrou na rede, mas a transferência não saiu. O valor volta para a conta, e só a taxa da rede foi cobrada.")
        }
    }

    // MARK: Notas da tela de destino e de valor

    static let newImplicit = kitText("Esta conta ainda não tem registro na rede NEAR. O primeiro envio a cria, e a rede cobra a mais por conta nova, cerca de 0,007 NEAR hoje, junto da taxa. Confira que é uma conta NEAR, e não um endereço de outra rede sem o 0x.")
    static let contractDestination = kitText("Esta conta tem um contrato. Confira com quem vai receber se ela aceita NEAR enviado direto.")

    /// A parte do saldo que o armazenamento da conta prende, quando prende. Conta de ate
    /// 770 bytes (a de uma chave so) nao prende nada.
    static func reserveNote(_ sender: NEARAccountState, rules: NEARProtocolRules) -> String? {
        let locked = sender.amount.subtractingReportingUnderflow(sender.liquid(storageAmountPerByte: rules.storageAmountPerByte)) ?? 0
        guard !locked.isZero else { return nil }
        return kitText("\(near(locked)) ficam presos pelo armazenamento da conta na rede e ficam fora do máximo.")
    }

    static func feeNote(_ cost: NEARTransferCost) -> String {
        kitText("Taxa da rede: cerca de \(near(cost.expected)). O máximo deixa \(near(cost.reserved)) reservados para a taxa, e o que não for usado volta para a conta.")
    }

    static func near(_ yocto: BigUInt) -> String {
        EngineFormat.amount(yocto, decimals: Chain.near.nativeDecimals, symbol: "NEAR")
    }
}
