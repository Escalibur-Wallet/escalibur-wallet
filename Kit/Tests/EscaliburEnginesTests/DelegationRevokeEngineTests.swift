import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import Foundation
import Testing
@testable import EscaliburEngines

/// O motor da remocao EIP-7702: o que ele conclui das leituras (revisao independente de 08/12/2026, M1, B1, B4).
@Suite("EVM: o motor da remocao da delegacao")
struct DelegationRevokeEngineTests {
    typealias Engine = EVMDelegationRevokeEngine
    static let old = try! EVMAddress("0x63c0c19a282a1B52b07dD5a65b58948A07DAE32B")
    static let other = try! EVMAddress("0x7702cb554e6bFb442cb743A7dF23154544a7176C")

    @Test("Depois do recibo: o contrato antigo e leitura atrasada, outro contrato e reinstalacao")
    func judge() {
        #expect(Engine.judge(.some(.some(.none)), original: Self.old) == .removed)
        #expect(Engine.judge(.some(.some(.delegation(Self.old))), original: Self.old) == .stale)
        #expect(Engine.judge(.some(.some(.delegation(Self.other))), original: Self.old) == .reinstalled(Self.other))
        #expect(Engine.judge(.some(.some(.contract)), original: Self.old) == .otherCode)
        #expect(Engine.judge(.some(nil), original: Self.old) == .unknown)
        #expect(Engine.judge(nil, original: Self.old) == .unknown)
    }

    static func settle(_ readings: [Engine.Outcome], attempts: Int = 12) async -> (Engine.Final, Int) {
        final class Counter: @unchecked Sendable { var reads = 0 }
        let counter = Counter()
        let final = await Engine.settle(original: old, attempts: attempts, firm: 3, read: {
            defer { counter.reads += 1 }
            return counter.reads < readings.count ? readings[counter.reads] : readings.last!
        }, pause: {})
        return (final, counter.reads)
    }

    @Test("Leitura atrasada: o contrato antigo nao vira o aviso forte, e a remocao aparece depois")
    func staleThenRemoved() async {
        let (final, reads) = await Self.settle([.stale, .stale, .stale, .stale, .removed])
        #expect(final == .removed && reads == 5)
        // So atrasada, ate o fim: pendente, nunca "continua instalado".
        #expect(await Self.settle([.stale]).0 == .pending)
        #expect(await Self.settle([.unknown]).0 == .pending)
    }

    @Test("Reinstalacao: so com outro contrato em tres leituras seguidas, com o endereco novo")
    func reinstalled() async {
        #expect(await Self.settle([.reinstalled(Self.other)]).0 == .reinstalled(Self.other))
        // Duas seguidas e depois a remocao: removido.
        #expect(await Self.settle([.reinstalled(Self.other), .reinstalled(Self.other), .removed]).0 == .removed)
        // Intercalada com a leitura atrasada: a sequencia recomeca.
        let (final, reads) = await Self.settle([.reinstalled(Self.other), .stale, .reinstalled(Self.other), .reinstalled(Self.other),
                                                .reinstalled(Self.other)])
        #expect(final == .reinstalled(Self.other) && reads == 5)
        #expect(await Self.settle([.otherCode]).0 == .reinstalled(nil))
    }

    @Test("Sem contrato so com todos os operadores; sem a confirmacao, nao deu para conferir")
    func cleanNeedsEveryone() {
        #expect(Engine.reading(.none, everyone: .some(.some(.none))) == .clean)
        #expect(Engine.reading(.none, everyone: .some(nil)) == .unknown)
        #expect(Engine.reading(.none, everyone: nil) == .unknown)
        #expect(Engine.reading(.none, everyone: .some(.some(.delegation(Self.old)))) == .delegated(Self.old))
        #expect(Engine.reading(.delegation(Self.old), everyone: nil) == .delegated(Self.old))
        #expect(Engine.reading(.contract, everyone: nil) == .otherCode)
    }

    @Test("Transmissao: so a recusa do operador e firme; sem resposta, a entrada da fila fica")
    func ambiguousBroadcast() {
        #expect(!Engine.maybeSent(ReaderError.broadcastRejected(.nonceTooLow, code: "x")))
        #expect(!Engine.maybeSent(ReaderError.broadcastRejected(.underpriced, code: "x")))
        #expect(Engine.maybeSent(ReaderError.broadcastRejected(.alreadyKnown, code: "x")))
        #expect(Engine.maybeSent(ReaderError.broadcastMismatch))
        #expect(Engine.maybeSent(URLError(.timedOut)))
    }
}
