import Foundation

/// O orcamento da chave da 1inch neste aparelho (15/12/2026). A chave e uma so para todos os usuarios do app, e o plano gratis
/// da 1inch da 60 pedidos por minuto para a conta inteira (e 100 mil por mes); acima disso ela responde 429 a todo mundo. O
/// "Renovar todas" de 50 ordens fazia ~150 pedidos em poucos minutos de um aparelho so. Daqui, um aparelho nunca passa de
/// `perMinute` pedidos por minuto, com uma rajada curta de `burst`, a qualquer endereco da 1inch (`OneInchClient`: a taxa, o
/// envio, as listas e a consulta pelo hash). Um so para o processo (`shared`), para todas as instancias do cliente.
///
/// Cada chamada reserva a vez dela na fila (o GCRA, "virtual scheduling": a hora teorica da proxima vez anda `interval` a cada
/// reserva, e ate `burst` reservas seguidas saem sem espera) e espera fora do ator. A espera tem teto: a tela espera ate
/// `interactiveWait`; passado, a chamada falha com o 429 de sempre (`HTTPClient.Failure.status(429)`, "os provedores estao
/// limitando as consultas"), sem sair do aparelho. O lote diz que pode esperar mais (`patience`, `.patient`, ate
/// `patientWait`). O 429 de verdade da 1inch (`noteRateLimited`) corta o ritmo pela metade, sem rajada, por `backoffTime`.
public actor OneInchRateLimiter {
    /// Quem pede: a tela (espera curta) ou o lote (pode esperar a vez).
    public enum Patience: Sendable, Equatable {
        case interactive
        case patient
    }

    /// O lote diz que pode esperar: `OneInchRateLimiter.$patience.withValue(.patient) { ... }`. Vale para as tarefas filhas
    /// (e as `Task {}` criadas dentro), e so ali; fora dele, toda chamada e da tela.
    @TaskLocal public static var patience: Patience = .interactive

    public static let shared = OneInchRateLimiter()

    /// Auditoria de 17/12/2026, H2: o teto publicado do plano da chave (o gratis "Dev" da 1inch Business: 60 pedidos por minuto,
    /// 1 por segundo, e 100 mil por mes; business.1inch.com/pricing e help.1inch.com, artigo 8703748). Era a metade (30), um
    /// teto nosso: o lote andava a 20 por minuto, e 100 ordens da 1inch nao saiam em menos de 5 minutos. Agora o lote anda a 40
    /// (`patientShare`) e a tela a 60 sem lote. O 429 da 1inch (a chave e uma so para todos os aparelhos) corta o ritmo pela
    /// metade por `backoffTime` (`noteRateLimited`), e o envio em lote espera e confere antes de mandar de novo
    /// (`RenewBatchSender.rateLimitRetries`).
    public static let defaultPerMinute: Double = 60
    public static let defaultBurst = 6
    /// O teto da espera de uma chamada da tela (montar uma ordem, a lista das abertas, cancelar).
    public static let interactiveWait: TimeInterval = 20
    /// O teto da espera de uma chamada do lote (a fila do lote inteiro cabe nele com folga: 200 ordens a 40 por minuto).
    public static let patientWait: TimeInterval = 5 * 60
    /// Quanto tempo o ritmo fica pela metade depois de um 429 da 1inch.
    public static let backoffTime: TimeInterval = 3 * 60

    /// O intervalo entre duas vezes no ritmo normal.
    let interval: TimeInterval
    /// Quantas vezes adiantadas a rajada deixa sair sem espera (`burst - 1` intervalos).
    let tolerance: TimeInterval
    private let clock: @Sendable () -> TimeInterval
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    /// A hora teorica da proxima vez (GCRA). Comeca no passado: a primeira rajada sai sem espera.
    private var theoretical: TimeInterval?
    /// Pentest de 15/12/2026, I2: a fila do lote anda num trilho proprio, a 2/3 do ritmo (`patientShare`), e nunca empurra a da
    /// tela. Antes, as reservas do lote (ate 5 minutos adiante) ficavam na frente da tela, e toda chamada da tela passava dos
    /// 20 s e falhava com o 429 enquanto o "Renovar todas" corria. Com o lote andando, a tela fica com o terco que sobra;
    /// sem lote, com o ritmo inteiro. A soma dos dois nunca passa de `perMinute` (fora as rajadas).
    private var patientTheoretical: TimeInterval?
    public static let patientShare: Double = 2.0 / 3.0
    /// Ate quando o ritmo fica pela metade (o 429 da 1inch).
    private var slowUntil: TimeInterval?

    /// `clock`: segundos que so andam (no app, o tempo desde o boot). `sleep`: a espera de verdade (os testes dao a deles).
    public init(perMinute: Double = defaultPerMinute, burst: Int = defaultBurst,
                clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1_000_000_000)) }) {
        interval = 60 / max(perMinute, 0.001)
        tolerance = TimeInterval(max(burst, 1) - 1) * (60 / max(perMinute, 0.001))
        self.clock = clock
        self.sleep = sleep
    }

    /// Espera a vez desta chamada. Lanca o 429 de sempre (`HTTPClient.Failure.status(429)`) quando a espera passaria do teto
    /// de quem pede (`patience`; sem valor, o do contexto, `OneInchRateLimiter.patience`): nada sai do aparelho e a vez nao e
    /// tomada. Cancelada no meio da espera, lanca o cancelamento (a vez reservada fica perdida: so mais devagar, nunca mais
    /// depressa).
    /// `maxWait`: um teto menor que o de quem pede (pentest de 15/12/2026, F2: o envio de uma ordem so, fora do lote, espera no
    /// maximo `OneInchClient.singleSubmitWait`); nil, o de sempre.
    public nonisolated func acquire(_ patience: Patience? = nil, maxWait: TimeInterval? = nil) async throws {
        let who = patience ?? Self.patience
        guard let wait = await reserve(who, maxWait: maxWait) else { throw HTTPClient.Failure.status(429) }
        if wait > 0 { try await sleep(wait) }
    }

    /// Reserva a proxima vez e devolve quanto falta para ela; nil quando passaria do teto (nada e reservado).
    func reserve(_ patience: Patience, maxWait: TimeInterval? = nil) -> TimeInterval? {
        let now = clock()
        let slow = slowUntil.map { now < $0 } ?? false
        let early = slow ? 0 : tolerance
        let pace = slow ? interval * 2 : interval
        // I2: o lote no trilho dele, a 2/3 do ritmo; a tela no dela, com o ritmo inteiro sem lote andando e o terco que sobra
        // com ele.
        let batchRunning = patientTheoretical.map { $0 > now } ?? false
        let step: TimeInterval
        let current: TimeInterval?
        switch patience {
        case .patient:
            step = pace / Self.patientShare
            current = patientTheoretical
        case .interactive:
            step = batchRunning ? pace / (1 - Self.patientShare) : pace
            current = theoretical
        }
        let base = current ?? now
        let at = max(now, base - early)
        let wait = at - now
        let ceiling = patience == .patient ? Self.patientWait : Self.interactiveWait
        guard wait <= min(ceiling, maxWait ?? ceiling) else { return nil }
        let next = max(base, now) + step
        if patience == .patient { patientTheoretical = next } else { theoretical = next }
        return wait
    }

    /// A 1inch respondeu 429: o ritmo cai pela metade, sem rajada, por `backoffTime` (outro 429 no meio estica o prazo), e a
    /// proxima vez fica pelo menos um intervalo lento adiante.
    public func noteRateLimited() {
        let now = clock()
        slowUntil = max(slowUntil ?? now, now + Self.backoffTime)
        theoretical = max(theoretical ?? now, now) + interval * 2
        if let patient = patientTheoretical { patientTheoretical = max(patient, now) + interval * 2 / Self.patientShare }
    }

    /// So para os testes: o ritmo esta pela metade agora?
    func isSlow() -> Bool { slowUntil.map { clock() < $0 } ?? false }

    /// Auditoria 2 de 17/12/2026, item 2: a 1inch respondeu 429 ha menos de `backoffTime` (a chave e uma so para todos os
    /// usuarios do app, e outros podem esgota-la): a tela do lote diz "A 1inch está limitando as chamadas agora".
    public func limitedNow() -> Bool { isSlow() }
}
