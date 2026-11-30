#if canImport(Darwin)
@testable import EscaliburCold
import Foundation
import Testing

/// A foto do seletor (DESIGN 5.6): a busca que falha (a foto do iCloud que nao baixou) separada da foto que nao abre, e a
/// segunda tentativa depois de uma pausa, com um seletor de mentira no lugar do `loadTransferable`.
@Suite("Carteira fria: busca da foto do seletor")
struct ColdPictureFetchTests {
    /// Um seletor de mentira: devolve as respostas em ordem e conta as chamadas e as pausas.
    final class Seletor: @unchecked Sendable {
        enum Resposta { case bytes(Data), nada, erro }
        private let lock = NSLock()
        private var respostas: [Resposta]
        private(set) var chamadas = 0
        private(set) var pausas: [Duration] = []

        init(_ respostas: [Resposta]) { self.respostas = respostas }

        func carregar() throws -> Data? {
            lock.lock(); defer { lock.unlock() }
            chamadas += 1
            switch respostas.isEmpty ? .erro : respostas.removeFirst() {
            case .bytes(let data): return data
            case .nada: return nil
            case .erro: throw URLError(.notConnectedToInternet)
            }
        }

        func pausar(_ d: Duration) {
            lock.lock(); defer { lock.unlock() }
            pausas.append(d)
        }
    }

    static func buscar(_ seletor: Seletor) async throws -> Data {
        try await ColdPictureFetch.fetch(pause: .milliseconds(5), sleep: { seletor.pausar($0) }) { try seletor.carregar() }
    }

    static let foto = Data([0xFF, 0xD8, 0xFF, 0xD9])

    @Test("a foto que chega na primeira vez nao espera nem tenta de novo")
    func primeiraVez() async throws {
        let seletor = Seletor([.bytes(Self.foto)])
        #expect(try await Self.buscar(seletor) == Self.foto)
        #expect(seletor.chamadas == 1 && seletor.pausas.isEmpty)
    }

    @Test("erro, nada ou vazio na primeira vez: uma pausa e a segunda tentativa entrega")
    func segundaVez() async throws {
        for primeira in [Seletor.Resposta.erro, .nada, .bytes(Data())] {
            let seletor = Seletor([primeira, .bytes(Self.foto)])
            #expect(try await Self.buscar(seletor) == Self.foto)
            #expect(seletor.chamadas == 2 && seletor.pausas == [.milliseconds(5)])
        }
    }

    @Test("falhou nas duas: nao baixou, e para na segunda (sem terceira)")
    func naoBaixou() async {
        for respostas in [[Seletor.Resposta.erro, .erro], [.nada, .nada], [.erro, .nada], [.nada, .bytes(Data())]] {
            let seletor = Seletor(respostas + [.bytes(Self.foto)])
            await #expect(throws: ColdPictureFetch.Failure.notFetched) { try await Self.buscar(seletor) }
            #expect(seletor.chamadas == 2)
        }
    }

    @Test("cancelada (outra foto ou a tela fechou): nao tenta de novo e nao vira aviso")
    func cancelada() async {
        let seletor = Seletor([.erro, .bytes(Self.foto)])
        let tarefa = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Self.buscar(seletor)
        }
        await #expect(throws: CancellationError.self) { try await tarefa.value }
        #expect(seletor.chamadas == 0)
        let parada = Seletor([])
        let doSeletor = Task { () async throws -> Data in
            try await ColdPictureFetch.fetch(pause: .zero, sleep: { _ in }) {
                _ = try? parada.carregar()
                throw CancellationError()
            }
        }
        await #expect(throws: CancellationError.self) { try await doSeletor.value }
        #expect(parada.chamadas == 1)
        #expect(ColdPictureFetch.failure(for: CancellationError()) == nil)
    }

    @Test("cada falha no seu aviso: nao baixou, ou chegou e o abridor recusou")
    func avisos() {
        #expect(ColdPictureFetch.failure(for: ColdPictureFetch.Failure.notFetched) == .notFetched)
        #expect(ColdPictureFetch.failure(for: ColdPictureFetch.Failure.unreadable) == .unreadable)
        #expect(ColdPictureFetch.failure(for: ColdPictureError.unreadable) == .unreadable)
        #expect(ColdPictureFetch.failure(for: URLError(.notConnectedToInternet)) == .unreadable)
    }

    @Test("a busca e a abertura juntas: os bytes que chegam e nao abrem sao a foto que nao abre, nao a que nao baixou")
    func buscarEAbrir() async throws {
        let seletor = Seletor([.erro, .bytes(Data("GIF89a".utf8) + Data(count: 64))])
        let data = try await Self.buscar(seletor)
        do {
            _ = try ColdPictureSource.open(data)
            Issue.record("um GIF passou pelo abridor")
        } catch {
            #expect(ColdPictureFetch.failure(for: error) == .unreadable)
        }
    }
}
#endif
