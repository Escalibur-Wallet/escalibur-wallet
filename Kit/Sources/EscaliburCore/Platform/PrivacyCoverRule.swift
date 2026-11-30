/// Quando a capa de privacidade (a calculadora zerada, ou a capa da marca) cobre o app. Aqui so a regra, sem UIKit, para os
/// testes do Kit; o app (PlatformGuards) liga os eventos do iPhone a ela.
///
/// O iPhone deixa o app inativo, sem tirar ele da frente, sempre que uma folha do sistema abre por cima: o Face ID, o
/// codigo do iPhone, a folha do NFC. Cobrir em toda inatividade trocava a tela de tras pela calculadora a cada Face ID e a
/// cada toque na Escalibur Cold, como se o app tivesse travado (visto no iPhone do dono, 29/11/2026). A capa continua em:
/// - toda ida para o segundo plano (`didEnterBackground`), sempre, antes da foto do seletor de apps;
/// - toda inatividade que nao vem de uma folha que o proprio app abriu (Central de Controle, notificacao, seletor de apps).
/// Uma folha nossa vale no maximo `ownSheetLimit` (60 s), para a marca nunca ficar presa: depois disso a inatividade cobre.
public struct PrivacyCoverRule: Sendable {
    /// Quanto uma folha nossa aberta segura a capa. O Face ID e a folha do NFC (cerca de 20 s pelo iOS) cabem com folga.
    public static let ownSheetLimit: Double = 60

    /// As folhas nossas abertas agora, cada uma com o instante em que abriu (segundos desde o boot).
    private var open: [Int: Double] = [:]
    private var next = 0

    public init() {}

    /// Uma folha do sistema que o app vai abrir agora (antes de chamar o Face ID ou de abrir a sessao do NFC). Devolve a
    /// marca que `sheetEnded` tira.
    public mutating func sheetWillOpen(at now: Double) -> Int {
        next += 1
        open[next] = now
        return next
    }

    /// A folha fechou (o Face ID respondeu, a sessao do NFC acabou). Marca desconhecida ou repetida nao muda nada.
    public mutating func sheetEnded(_ mark: Int) {
        open[mark] = nil
    }

    /// Ha uma folha nossa aberta, dentro do prazo.
    public func ownSheetOpen(at now: Double) -> Bool {
        open.values.contains { now >= $0 && now - $0 <= Self.ownSheetLimit }
    }

    /// O app vai ficar inativo (`willResignActive`): cobre, salvo com uma folha nossa aberta dentro do prazo.
    public func coversOnResignActive(at now: Double) -> Bool { !ownSheetOpen(at: now) }

    /// O app foi para o segundo plano: cobre sempre, com ou sem folha nossa.
    public func coversOnEnterBackground() -> Bool { true }
}
