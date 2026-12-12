import EscaliburCore
import EscaliburKeys
import EscaliburNetwork
import Foundation

/// O modo calculadora no nucleo do Android: o mesmo cofre do iOS (`RootKeyVault.unlockFromCalculator`, a marca
/// `calc.modo`, os erros que contam e nunca apagam), o mesmo motor (`CalculatorMachine`) e o mesmo portao dos digitos
/// (`CalculatorPINGate`). A tela Kotlin so manda a tecla e desenha o visor que volta: os digitos crus de uma tentativa
/// ficam aqui, num `SecureBytes`, e o PIN da calculadora nunca passa pelo Java nem e comparado em Kotlin.
///
/// Diferenca do iOS, escolhida pelo caminho mais restritivo: no Android o modo calculadora nao liga junto com o Super
/// Security. No iPhone, o bilhete `and.calc` nao da nada novo a quem tem execucao de codigo, porque o Secure Enclave ja
/// responde "sim" ou "nao" para qualquer senha da `kand.pin` (adendo, "Fato novo"). No Android a `kand.pin` e uma chave
/// HMAC sem senha: ela calcula para qualquer senha e nao diz se acertou, e hoje o unico embrulho dela fica dentro da
/// camada da biometria. O bilhete seria o primeiro texto conferivel da `kand.pin` fora da biometria, e com root no
/// celular o PIN passaria a ser adivinhavel sem a biometria do dono. Entao o bilhete nunca e gravado aqui: ligar o modo
/// com o Super Security ligado, e ligar o Super Security com o modo ligado, sao recusados (docs/android.md).
enum Calculadora {
    /// O que so a memoria guarda entre um pedido e outro.
    private final class Memoria: @unchecked Sendable {
        let portao = CalculatorPINGate()
        /// A tentativa que o "=" separou, a espera do `calculadora.conferir` que a tela manda logo depois.
        var pendente: (pin: SecureBytes, em: TimeInterval)?
        /// O recibo do ultimo ligar: so ele desfaz a marca quando o icone nao trocou, uma vez e por 2 minutos (o cofre
        /// confere o prazo).
        var recibo: RootKeyVault.CalculatorEnableReceipt?
        /// A tela "biometria desligada" que acabou de aparecer, depois do PIN certo.
        var aviso: RootKeyVault.CalculatorNoticePass?
        /// O espelho da marca: o icone de calculadora ativo no lancador, que a tela le do sistema e conta aqui.
        var icone = false
    }

    private static let guarda = Guarda(Memoria())

    /// Ate quando a tentativa separada pelo "=" espera a conferencia: a tela pede na hora; depois disso, sai zerada.
    private static let validade: TimeInterval = 10

    /// O modo ligado, como o iOS decide: a marca no cofre ou o icone de calculadora. "Nao sei" da marca nao liga aqui,
    /// como no iPhone; quem precisa da duvida a favor da calculadora (os avisos, o apagar) le o cofre direto.
    static var ligado: Bool {
        Chaves.root.calculatorModeState == .present || guarda.withLock { $0.icone }
    }

    /// Os avisos e a conferencia de fundo ficam calados: com o modo ligado, e tambem com a marca que o cofre nao sabe dizer.
    static var calaAvisos: Bool { ligado || Chaves.root.calculatorModeState == .unknown }

    // MARK: Pedidos sem segredo

    static func chamar(_ metodo: String, _ pedido: JSONValue) throws -> Data {
        switch metodo {
        case "calculadora.tecla":
            guard let tecla = teclaDe(pedido["tecla"]?.stringValue) else { throw Nucleo.Falha(erro: "calculadora.tecla") }
            return try Nucleo.json(apertar(tecla))
        case "calculadora.visor":
            return try Nucleo.json(guarda.withLock { (estado: inout Memoria) -> Visor in visor(estado.portao, conferir: false) })
        case "calculadora.zerar":
            zerar()
            return try Nucleo.json(guarda.withLock { (estado: inout Memoria) -> Visor in visor(estado.portao, conferir: false) })
        case "calculadora.conferir":
            return try conferir()
        case "calculadora.avisoVisto":
            // O dono viu a tela da biometria desligada e tocou em Continuar: o proximo "=" com o PIN certo abre, uma vez.
            if let passe = guarda.withLock({ (estado: inout Memoria) -> RootKeyVault.CalculatorNoticePass? in
                defer { estado.aviso = nil }
                return estado.aviso
            }) {
                Chaves.root.acknowledgeCalculatorNotice(passe)
            }
            zerar()
            return try Nucleo.json(["ok": true])
        case "calculadora.espelho":
            let icone = pedido["icone"]?.boolValue ?? false
            guarda.withLock { $0.icone = icone }
            return try Nucleo.json(Estado.agora())
        case "calculadora.desfazer":
            // O icone nao trocou logo depois de ligar: so o recibo deste ligar tira a marca (revisao final, P1).
            if let recibo = guarda.withLock({ (estado: inout Memoria) -> RootKeyVault.CalculatorEnableReceipt? in
                defer { estado.recibo = nil }
                return estado.recibo
            }) {
                Chaves.root.revertCalculatorMark(receipt: recibo)
            }
            return try Nucleo.json(Estado.agora())
        default:
            throw Nucleo.Falha(erro: "metodo desconhecido: \(metodo)")
        }
    }

    // MARK: Ligar e desligar (com segredo)

    /// Ligar e desligar pedem o PIN e a biometria (decisao do dono 7), pelo `pinEBiometria` do Kotlin.
    static func chamarComSegredo(_ metodo: String, credencial: Credencial) throws -> Data {
        guard case .pinEBiometria(let pin, let motivo) = credencial else {
            credencial.zerar()
            throw RootKeyVault.Failure.biometryRequired
        }
        defer { pin.wipe() }
        switch metodo {
        case "calculadora.ligar":
            // O Super Security nao anda junto no Android (ver o comeco deste arquivo).
            guard Chaves.root.securityMode == .normal else { throw Nucleo.Falha(erro: "calculadora.comSuperSecurity") }
            let recibo: RootKeyVault.CalculatorEnableReceipt
            do {
                recibo = try Chaves.root.enableCalculatorMode(pin: pin, reason: motivo)
            } catch RootKeyVault.Failure.wiped {
                Sessao.shared.apagarTudo()
                throw RootKeyVault.Failure.wiped
            } catch RootKeyVault.Failure.hardenedModeActive {
                // O Super Security ligou entre a conferencia acima e a trava do cofre: o cofre recusou la dentro
                // (`allowsCalculatorTicket`), e a tela mostra o mesmo texto.
                throw Nucleo.Falha(erro: "calculadora.comSuperSecurity")
            }
            guarda.withLock { $0.recibo = recibo }
            // Ligar muda o bloqueio para "Assim que sair do app"; depois da para escolher outro tempo.
            try? Sessao.shared.alterar { $0.settings.autoLockSeconds = 0 }
            return try Nucleo.json(Estado.agora())
        case "calculadora.desligar":
            do {
                try Chaves.root.disableCalculatorMode(pin: pin, reason: motivo)
            } catch RootKeyVault.Failure.wiped {
                Sessao.shared.apagarTudo()
                throw RootKeyVault.Failure.wiped
            }
            guarda.withLock { $0.recibo = nil }
            return try Nucleo.json(Estado.agora())
        default:
            throw Nucleo.Falha(erro: "metodo desconhecido: \(metodo)")
        }
    }

    // MARK: As teclas

    private static func teclaDe(_ nome: String?) -> CalculatorPINGate.Key? {
        switch nome {
        case let digito? where digito.count == 1 && digito.allSatisfy(\.isASCII):
            guard let valor = Int(digito), (0...9).contains(valor) else { return nil }
            return .digit(valor)
        case "virgula": return .decimal
        case "apagar": return .back
        case "limpar": return .clear
        case "sinal": return .sign
        case "porcento": return .percent
        case "mais": return .op(.add)
        case "menos": return .op(.subtract)
        case "vezes": return .op(.multiply)
        case "dividir": return .op(.divide)
        case "igual": return .equals
        default: return nil
        }
    }

    /// A tecla e o visor que fica. No "=" de uma tentativa (o primeiro "=" da abertura, so com os digitos de um PIN antes
    /// dele: `CalculatorPINGate`), os digitos crus vao para `pendente` e a resposta diz `conferir`: a tela pede a
    /// conferencia logo depois, fora desta chamada, e o visor ja e o de um "=" de conta.
    private static func apertar(_ tecla: CalculatorPINGate.Key) -> Visor {
        let tamanhos = Chaves.root.pinLengths
        return guarda.withLock { (estado: inout Memoria) -> Visor in
            guard let tentativa = estado.portao.press(tecla, pinLengths: { tamanhos }) else {
                return visor(estado.portao, conferir: false)
            }
            estado.pendente?.pin.wipe()
            estado.pendente = (tentativa, PINPolicy.uptime)
            estado.portao.checking = true
            return visor(estado.portao, conferir: true)
        }
    }

    /// A conferencia da tentativa separada pelo "=": o cofre conta antes de avaliar, nunca apaga, e com o PIN certo pede a
    /// biometria e abre a carteira completa, como o destravar normal. A resposta e o estado do app aberto; ou, so quando o
    /// PIN foi conferido e estava certo, o que a tela explica; ou nada (`ok` falso), sem dizer por que.
    private static func conferir() throws -> Data {
        let tomada = guarda.withLock { (estado: inout Memoria) -> SecureBytes? in
            defer { estado.pendente = nil }
            guard let pendente = estado.pendente else {
                estado.portao.checking = false
                return nil
            }
            guard PINPolicy.uptime - pendente.em <= validade else {
                pendente.pin.wipe()
                estado.portao.checking = false
                return nil
            }
            return pendente.pin
        }
        guard let pin = tomada else { return try Nucleo.json(["ok": false]) }
        defer {
            pin.wipe()
            guarda.withLock { $0.portao.checking = false }
        }
        // Na espera da escada, o "=" nao chama o cofre: o visor ja e o de uma conta.
        guard Chaves.root.throttleRemaining() <= 0 else { return try Nucleo.json(["ok": false]) }
        do {
            try Sessao.shared.destrancarPelaCalculadora(pin: pin)
            return try Nucleo.json(Estado.agora())
        } catch let recusa as RootKeyVault.CalculatorRefusal {
            return try Nucleo.json(explicacao(recusa))
        } catch {
            // O app travou no meio, ou a carteira nao abriu depois do cofre: nada muda na tela.
            return try Nucleo.json(["ok": false])
        }
    }

    /// O que a tela explica, so com o PIN conferido e certo (o `CalculatorNotice` do iOS). Fora disso, nada.
    private static func explicacao(_ recusa: RootKeyVault.CalculatorRefusal) -> [String: JSONValue] {
        guard recusa.pinConfirmed else { return ["ok": .bool(false)] }
        if recusa.failure == .biometryNotEnabled, let passe = recusa.notice {
            guarda.withLock { $0.aviso = passe }
            return ["ok": .bool(false), "aviso": .string("biometriaDesligada")]
        }
        switch recusa.failure {
        case .biometryHold(let segundos):
            return ["ok": .bool(false), "aviso": .string("biometriaMudou"), "segundos": .number(segundos)]
        case .biometryLockedOut, .biometryUnavailable, .biometryNotEnrolled, .biometryRequired, .hardenedSlotLost, .hardenedFaceKeyFailed:
            return ["ok": .bool(false), "aviso": .string("recusa"), "codigo": .string("cofre." + String(describing: recusa.failure))]
        default:
            return ["ok": .bool(false)]
        }
    }

    // MARK: Zerar

    /// Ao ir para o fundo, ao travar e ao sair da tela: a conta, os digitos e a tentativa separada saem. A tela da
    /// biometria desligada tambem: o passe dela o cofre descarta junto com o rosto.
    ///
    /// E tambem o que arma o portao (uma chance por abertura, 10/12/2026): so passam por aqui o `foiParaSegundoPlano` e o
    /// `travar` da `Sessao`, o `calculadora.zerar` da tela (a cada volta do fundo, `Ciclo.vinda`, e ao montar a tela, o
    /// que so acontece depois de travar ou de a Activity passar pelo onStop) e o voltar da tela que so quem acertou o PIN
    /// ve. Nenhuma tecla arma.
    static func zerar() {
        guarda.withLock { (estado: inout Memoria) in
            // S2: a tentativa separada pelo "=" que a tela ainda nao mandou conferir sai aqui, e ninguem mais a confere: a
            // marca da conferencia sai junto (ficava presa em `true`, e o "=" deixava de abrir a carteira).
            estado.portao.reset(pendingDiscarded: estado.pendente != nil)
            estado.pendente?.pin.wipe()
            estado.pendente = nil
            estado.aviso = nil
        }
    }

    /// Apagar tudo: o recibo vai junto (a marca ja foi no cofre).
    static func esquecer() {
        zerar()
        guarda.withLock { $0.recibo = nil }
    }

    // MARK: O visor

    /// O que a tela desenha: o numero na regiao (nil no Erro), a linha da conta, o operador aceso, o rotulo da tecla de
    /// apagar e a virgula da regiao. Nunca os digitos crus.
    struct Visor: Encodable {
        let numero: String?
        let conta: String
        let operador: String?
        let limpar: String
        let virgula: String
        let conferir: Bool
    }

    private static func visor(_ portao: CalculatorPINGate, conferir: Bool) -> Visor {
        let estilo = NumberStyle.current
        let maquina = portao.machine
        let operador: String?
        switch maquina.pendingOperator {
        case .add?: operador = "mais"
        case .subtract?: operador = "menos"
        case .multiply?: operador = "vezes"
        case .divide?: operador = "dividir"
        case nil: operador = nil
        }
        return Visor(numero: maquina.display(style: estilo), conta: maquina.expression(style: estilo), operador: operador,
                     limpar: maquina.showsClearEntry ? "C" : "AC", virgula: estilo.decimal, conferir: conferir)
    }
}
