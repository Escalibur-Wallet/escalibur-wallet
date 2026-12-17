import Foundation

/// O corpo de um teste que so faz conta (segundos ou minutos de CPU, sem `await`) numa thread propria, fora do pool
/// cooperativo (17/12/2026). Na suite inteira em paralelo, o pool tem uma thread por nucleo para todos os testes; cada teste
/// pesado chamado direto prendia uma delas do comeco ao fim, e os testes leves com muitos `await` (os vereditos com tres
/// donos, por exemplo) esperavam na fila ate passar do `timeLimit` de 1 minuto, rodando sozinhos em 0,07 s. Aqui a conta
/// divide a CPU com o resto pelo escalonador do sistema, e o pool fica para quem espera.
///
/// O `#expect` fica do lado de quem chama (o teste registra o problema pela tarefa dele): `work` so devolve o resultado.
func foraDoPool<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        let thread = Thread { continuation.resume(with: Result { try work() }) }
        // Folga para a conta em Debug: 8 MB, como a thread principal, e nao os 512 KB de uma thread nova.
        thread.stackSize = 8 << 20
        thread.start()
    }
}
