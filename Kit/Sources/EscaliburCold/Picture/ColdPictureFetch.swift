#if canImport(Darwin)
import Foundation

/// Do toque na galeria aos bytes da foto (DESIGN 5.6), so na memoria. A foto que so esta no iCloud precisa ser baixada (e,
/// com `.compatible`, convertida de HEIC para JPEG) antes de chegar ao app, e essa busca pode falhar: a Apple da o exemplo do
/// seletor que tenta baixar do iCloud sem internet (PhotosPickerItem, "Bringing Photos picker to your SwiftUI app"). A busca
/// que falha nao e a foto que nao abre: aqui as duas ficam separadas, e a busca tenta mais uma vez depois de uma pausa, porque
/// a primeira chamada costuma ser a que pede o download. So no iPhone: quem chama e o seletor do app.
public enum ColdPictureFetch {
    public enum Failure: Error, Sendable, Equatable {
        /// O seletor nao entregou os bytes (um erro, nada ou vazio, nas duas vezes): a foto nao baixou do iCloud.
        case notFetched
        /// Os bytes chegaram e o `ColdPictureSource.open` recusou (formato, tamanho, remontagem).
        case unreadable
    }

    /// A pausa antes da segunda tentativa.
    public static let retryPause: Duration = .seconds(1)

    /// Os bytes da foto. `load` e o `loadTransferable` do seletor (nos testes, um de mentira): um erro, um `nil` ou nada na
    /// primeira vez esperam `pause` e tentam de novo; na segunda, `.notFetched`. Cancelar passa adiante, sem segunda vez.
    public static func fetch(pause: Duration = retryPause,
                             sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                             _ load: @Sendable () async throws -> Data?) async throws -> Data {
        for attempt in 1...2 {
            if attempt > 1 { try await sleep(pause) }
            try Task.checkCancellation()
            do {
                if let data = try await load(), !data.isEmpty { return data }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // O seletor tambem pode falhar porque a tela fechou: cancelado nao tenta de novo.
                try Task.checkCancellation()
            }
        }
        throw Failure.notFetched
    }

    /// O que a tela mostra para cada erro da busca e da abertura: `nil` para o cancelado (outra foto ou a tela fechou).
    public static func failure(for error: Error) -> Failure? {
        switch error {
        case is CancellationError: return nil
        case let failure as Failure: return failure
        default: return .unreadable
        }
    }
}
#endif
