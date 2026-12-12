import Foundation

/// Leituras independentes ao mesmo tempo, com o resultado e o erro de quando eram feitas uma depois da outra (09/12/2026).
/// `run(count:width:)` le `0..<count`, no maximo `width` de cada vez, e devolve os valores na ordem dos indices. Se alguma
/// falha, sai o erro da primeira que falha NA ORDEM dos indices (o mesmo da leitura em serie): assim que a falha de menor
/// indice esta decidida (todas antes dela deram certo), as outras sao canceladas, e nenhuma depois dela comeca.
enum OrderedReads {
    static func run<T: Sendable>(count: Int, width: Int,
                                 _ read: @escaping @Sendable (Int) async throws -> T) async throws -> [T] {
        guard count > 0 else { return [] }
        let width = max(1, width)
        return try await withThrowingTaskGroup(of: (Int, Result<T, any Error>).self) { group in
            var results = [Int: Result<T, any Error>]()
            var next = 0
            var firstFailure: Int?
            func launch() {
                guard next < (firstFailure ?? count) else { return }
                let index = next
                next += 1
                group.addTask {
                    do { return (index, .success(try await read(index))) } catch { return (index, .failure(error)) }
                }
            }
            for _ in 0..<min(width, count) { launch() }
            while let (index, result) = try await group.next() {
                results[index] = result
                if case .failure = result, index < (firstFailure ?? count) { firstFailure = index }
                if let failed = firstFailure, (0..<failed).allSatisfy({ results[$0] != nil }) {
                    group.cancelAll()
                    if case .failure(let error)? = results[failed] { throw error }
                }
                launch()
            }
            return try (0..<count).map { index in
                guard let result = results[index] else { throw CancellationError() }
                return try result.get()
            }
        }
    }
}
