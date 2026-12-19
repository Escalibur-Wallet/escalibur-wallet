import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburChains
@testable import EscaliburEngines
@testable import EscaliburNetwork

private typealias F = SolanaEngineFixtures
private typealias N = XRPLTestNetwork
private typealias S = StellarEngineTests

/// c-214: o envio ou a troca sem resposta na Solana, no XRP Ledger e na Stellar segura a conta so enquanto a transacao ainda
/// pode entrar, e sai pela prova de que o prazo dela passou (a altura de bloco, o ledger validado, o fechamento do ledger), e
/// nao por 30 minutos de relogio. O que estes testes seguram:
/// 1. nunca solta enquanto ela pode entrar (o prazo nao passou nas duas fontes, as fontes discordam, uma falha);
/// 2. solta assim que o prazo passou e ninguem a conhece;
/// 3. achada depois do prazo, e envio feito, nunca "nao entrou";
/// 4. o relogio do aparelho nao solta antes (a prova nao le relogio);
/// 5. o registro gravado e nunca transmitido sai pela mesma prova;
/// 6. a EVM nao muda;
/// 7. a recusa provada (M1) segue soltando na hora.
@Suite("c-214: o registro sem resposta sai pela prova do prazo, e nao por 30 minutos")
struct UnsureBoundTests {
    let wallet = UUID()

    // MARK: Solana

    func solana(floor: TimeInterval = 0) async throws -> (SolanaSendEngine, RecordedSolanaNetwork, SolanaTransferBook) {
        let network = try RecordedSolanaNetwork(balance: BigUInt(1_000_000_000))
        await network.setTokenState(try F.tolyUSDCState())
        let book = SolanaTransferBook(resendInterval: 0, expiryFloor: floor)
        return (SolanaSendEngine(network: network, book: book), network, book)
    }

    /// Um envio de SOL planejado e assinado, nunca transmitido (a resposta que nunca veio, ou o app morto antes de mandar).
    func solanaSigned(_ engine: SolanaSendEngine) async throws -> (SigningPlan, SignedTransaction) {
        let request = SendRequest(walletID: wallet, chain: .solana, asset: F.sol, account: F.account(try F.testKey()),
                                  destination: F.exchange.base58, tag: nil, amount: BigUInt(10_000_000), sendAll: false, feeLevel: .normal,
                                  utxoUsage: nil)
        let plan = try await engine.plan(request)
        return (plan, try F.sign(plan))
    }

    func record(_ chain: Chain, hash: String, bound: UnsureBound?, asset: Asset, bought: Asset? = nil) -> UnsureSend {
        UnsureSend(wallet: wallet, chainID: chain.id, address: "dono", hash: hash, sentAt: .now, asset: asset, amount: 1, recipient: nil,
                   bought: bought, bound: bound)
    }

    static let solanaExpired = SendLookup.failed(reason: "A transação venceu antes de entrar num bloco. Nada foi debitado. Pode enviar de novo.")

    @Test("Solana: o prazo dos bytes vai para o registro antes de sair, com o blockhash e o slot da leitura")
    func solanaBoundRecorded() async throws {
        let (engine, _, _) = try await solana()
        let (plan, signed) = try await solanaSigned(engine)
        let bound = try #require(await engine.unsureBound(for: plan, signed: [signed], window: .immediate))
        let wire = try SolanaWireTransaction(bytes: signed.raw)
        #expect(bound.kind == .solanaBlockHeight)
        #expect(bound.last == (try F.lastValidBlockHeight()))
        #expect(bound.blockhash == wire.message.recentBlockhash.base58)
        #expect(bound.readSlot == 7)
        #expect(abs(bound.knownSince.timeIntervalSinceNow) < 60)
        #expect(bound.expectedBy == bound.knownSince.addingTimeInterval(SolanaTransfers.expectedRelease))
        // c-215: a estimativa nunca diz menos que a espera de verdade (300 blocos e o estado finalizado, de 2 a 2,5 minutos).
        #expect(SolanaTransfers.expectedRelease >= 150)
        let unsure = record(.solana, hash: signed.id, bound: bound, asset: F.sol)
        #expect(UnsureBlockText.text([unsure], now: bound.knownSince)?.contains("cerca de 3 minutos") == true)
        #expect(UnsureBlockText.text([unsure], now: bound.knownSince.addingTimeInterval(100))?.contains("cerca de 1 minuto;") == true)
        // Bytes de outro plano (outro blockhash), ou nenhum: nada e gravado, e o registro segue a regra de antes.
        #expect(await engine.unsureBound(for: plan, signed: [], window: .immediate) == nil)
    }

    @Test("Solana: nunca transmitido, preso enquanto pode entrar, solto pela prova, e achado depois do prazo e envio feito")
    func solanaProof() async throws {
        let (engine, network, book) = try await solana()
        let (plan, signed) = try await solanaSigned(engine)
        let deadline = try F.lastValidBlockHeight()
        let bound = try #require(await engine.unsureBound(for: plan, signed: [signed], window: .immediate))
        let unsure = record(.solana, hash: signed.id, bound: bound, asset: F.sol)
        // Nada foi transmitido: o livro nao conhece a transacao (5).
        #expect(await book.transfer(signed.id) == nil)
        #expect(await network.sent.isEmpty)

        // (1) O prazo nao passou: nunca "falhou". O caminho de antes (o historico) diz "nao conhece", e a conta segue presa.
        await network.setHeight(deadline - 10)
        let early = await engine.lookup(unsure, chain: .solana)
        #expect(early == .notFound)
        guard case .keep(let held) = UnsureSends.step(unsure, lookup: early) else { Issue.record("saiu cedo"); return }
        #expect(UnsureSends.blocks(held))
        // (1) Passou na altura confirmada de uma fonte, mas nao na finalizada das duas com a folga: presa.
        await network.setHeight(deadline + 1_000)
        await network.setFinalized([deadline + 500, deadline + 10])
        #expect(await engine.lookup(unsure, chain: .solana) == .notFound)
        // (1) As duas fontes passaram, mas o blockhash ainda vale para um dono: presa.
        await network.setFinalized([deadline + 500, deadline + 400])
        await network.setBlockhashValid([false, true, false])
        #expect(await engine.lookup(unsure, chain: .solana) == .notFound)
        // (1) Uma fonte falhando: sem resposta, nada muda.
        await network.setBlockhashValid([false, false, false])
        await network.setStatusFails(true)
        #expect(await engine.lookup(unsure, chain: .solana) == .noAnswer)
        await network.setStatusFails(false)

        // (2) O prazo passou nas duas fontes com a folga, o blockhash nao vale em nenhum dono e nenhum historico conhece: venceu.
        let expired = await engine.lookup(unsure, chain: .solana)
        #expect(expired == Self.solanaExpired)
        #expect(UnsureSends.step(unsure, lookup: expired) == .dropped(reason: "A transação venceu antes de entrar num bloco. Nada foi debitado. Pode enviar de novo."))
        // O blockhash perguntado e o dos bytes, com o slot gravado no registro.
        #expect(await network.validityReadSlots.last == 7)

        // (3) Achada no historico depois do prazo: envio feito, nunca "nao entrou".
        await network.setStatus(signed.id, recent: nil, history: SolanaSignatureStatus(slot: 9, confirmationStatus: "finalized", error: nil))
        let landed = await engine.lookup(unsure, chain: .solana)
        #expect(landed == .confirmed)
        #expect(UnsureSends.step(unsure, lookup: landed) == .sent)
    }

    @Test("Solana: o relogio do aparelho nao solta nada, e o piso de tempo so atrasa")
    func solanaClock() async throws {
        let (engine, network, _) = try await solana(floor: 60)
        let (plan, signed) = try await solanaSigned(engine)
        let deadline = try F.lastValidBlockHeight()
        let bound = try #require(await engine.unsureBound(for: plan, signed: [signed], window: .immediate))
        let recorded = try #require(SolanaTransfers.deadline(bound))
        // (4) O relogio adiantado anos, com a rede dizendo que o prazo nao passou: presa.
        await network.setHeight(deadline - 10)
        for now in [Date.distantFuture, Date.distantPast, bound.knownSince.addingTimeInterval(86_400)] {
            #expect(await SolanaTransfers.lookup(signed.id, network: network, book: SolanaTransferBook(), recorded: recorded, now: now) == .notFound)
        }
        // A rede prova que venceu, mas o aparelho conhece o blockhash ha 30 s: o piso segura (defesa contra o par que mente).
        await network.setHeight(deadline + 1_000)
        await network.setFinalized([deadline + 900, deadline + 900])
        let book = SolanaTransferBook(expiryFloor: 60)
        #expect(await SolanaTransfers.lookup(signed.id, network: network, book: book, recorded: recorded,
                                             now: bound.knownSince.addingTimeInterval(30)) == .notFound)
        #expect(await SolanaTransfers.lookup(signed.id, network: network, book: book, recorded: recorded,
                                             now: bound.knownSince.addingTimeInterval(61)) == Self.solanaExpired)
    }

    // MARK: XRP Ledger

    /// O `tx` de mentira, como o rippled responde: "nao achada, busca completa" so quando o servidor ja validou todo o
    /// intervalo perguntado (`max_ledger` ate `validatedLedger`); sem o prazo na pergunta, ou com ele ainda aberto, "nao
    /// achada" sem a busca completa. `split`: o clio nunca completa a busca. `down`: o servidor desse host nao responde ao `tx`.
    ///
    /// c-216: `head` e a ponta validada que o `ledger` "validated" mostra (sem ele, `validatedLedger`); `headDown`: o servidor
    /// desse host nao responde a ela.
    static func xrpl(validatedLedger: UInt32, head: UInt32? = nil, headDown: String? = nil, split: Bool = false, down: String? = nil) throws -> FakeRPC {
        let fake = try N.fake()
        try N.validated(at: head ?? validatedLedger, on: fake, down: headDown)
        let expired = try EngineFixture.data("xrpl", "tx-nao-achado.json")
        let validated = try EngineFixture.data("xrpl", "tx-validado.json")
        let open = Data(#"{"result":{"error":"txnNotFound","searched_all":false,"status":"error"}}"#.utf8)
        fake.on("tx") { host, params in
            if let down, host.hasPrefix(down) { throw URLError(.timedOut) }
            if params["transaction"] as? String == N.validatedTx { return validated }
            if split, host.hasPrefix("clio") { return open }
            guard let max = params["max_ledger"] as? Int else { return open }
            return max <= Int(validatedLedger) ? expired : open
        }
        return fake
    }

    /// Tres donos (o piso do "todos dizem" e tres): o rippled, o clio e um segundo rippled.
    static func threeOperators(_ fake: FakeRPC) -> XRPLReader {
        XRPLReader(transport: fake, providers: N.providers + [EngineFixture.provider("segundo", "https://segundo.test")])
    }

    static let hashA = String(repeating: "AB", count: 32)

    func xrplBound(_ last: UInt32) -> UnsureBound {
        UnsureBound(kind: .xrplLedger, last: UInt64(last), knownSince: .now, expectedBy: .now.addingTimeInterval(90))
    }

    static let xrplExpired = SendLookup.failed(reason: "O prazo venceu antes de a transação entrar num ledger. Nada foi debitado.")

    @Test("XRP Ledger: o LastLedgerSequence da oferta vai para o registro; com ele a busca completa, dois ledgers alem, prova que nao entra mais")
    func xrplProof() async throws {
        let last = N.ledger
        let unsure = record(.xrpl, hash: Self.hashA, bound: xrplBound(last), asset: .native(.xrpl))
        // (2) Validados dois ledgers alem do prazo gravado, e todos os donos sem a transacao com a busca completa: nao entra
        // mais, e a conta solta.
        let engine = XRPLSendEngine(reader: N.reader(try Self.xrpl(validatedLedger: last + XRPLSendEngine.proofMargin)))
        let expired = await engine.lookup(unsure, chain: .xrpl)
        #expect(expired == Self.xrplExpired)
        guard case .dropped = UnsureSends.step(unsure, lookup: expired) else { Issue.record("deveria soltar"); return }
        #expect(await XRPLSendEngine(reader: Self.threeOperators(try Self.xrpl(validatedLedger: last + 2))).lookup(unsure, chain: .xrpl)
            == Self.xrplExpired)
        // (1) O registro de antes, sem prazo: a regra de antes ("nao conhece", 30 minutos depois da primeira resposta dessas).
        #expect(await engine.lookup(record(.xrpl, hash: Self.hashA, bound: nil, asset: .native(.xrpl)), chain: .xrpl) == .notFound)
        // (1) c-215: o ledger validado no prazo, ou um so alem dele: ainda sem a folga, presa ("nao conhece", nunca "falhou").
        for validated in [last, last + 1] {
            let early = XRPLSendEngine(reader: N.reader(try Self.xrpl(validatedLedger: validated)))
            #expect(await early.lookup(unsure, chain: .xrpl) == .notFound)
        }
        // (1) Um dono diz que nao entra mais, o outro ainda nao: nem "falhou", nem "a rede conhece" (que soltaria a conta). c-215:
        // a regra de antes ("nao conhece", os 30 minutos), e nao "sem resposta" para sempre.
        let split = XRPLSendEngine(reader: N.reader(try Self.xrpl(validatedLedger: last + 2, split: true)))
        let disagreeing = await split.lookup(unsure, chain: .xrpl)
        #expect(disagreeing == .notFound)
        guard case .keep(let held) = UnsureSends.step(unsure, lookup: disagreeing) else { Issue.record("saiu sem prova"); return }
        #expect(UnsureSends.blocks(held) && held.unseenSince != nil)
        // (3) Validada: envio feito.
        let landed = record(.xrpl, hash: N.validatedTx, bound: xrplBound(last), asset: .native(.xrpl))
        #expect(await engine.lookup(landed, chain: .xrpl) == .confirmed)
    }

    @Test("XRP Ledger: o \"nao entra mais\" tambem exige o ledger validado de todos lido a parte do tx; sem ele, a regra de antes")
    func xrplValidatedHead() async throws {
        let last = N.ledger
        let unsure = record(.xrpl, hash: Self.hashA, bound: xrplBound(last), asset: .native(.xrpl))
        func held(_ answer: SendLookup) -> Bool {
            guard answer == .notFound, case .keep(let kept) = UnsureSends.step(unsure, lookup: answer) else { return false }
            return UnsureSends.blocks(kept) && kept.unseenSince != nil
        }
        // c-216: os servidores dizem "busca completa, nao achada", mas a ponta validada deles esta abaixo do prazo mais a folga:
        // nao e prova ("nao conhece", os 30 minutos, nunca "falhou").
        // c-217: as pontas sao lidas antes, e sem elas na folga a pergunta com o prazo nem sai.
        for head in [last, last + 1] {
            let fake = try Self.xrpl(validatedLedger: last + 2, head: head)
            let early = XRPLSendEngine(reader: Self.threeOperators(fake))
            #expect(held(await early.lookup(unsure, chain: .xrpl)))
            #expect(!fake.calls.contains { $0.method == "tx" && $0.params["max_ledger"] != nil })
        }
        // Na folga, com a busca completa: venceu. As pontas de todos vem antes da pergunta com o prazo.
        let provenFake = try Self.xrpl(validatedLedger: last + 2, head: last + 2)
        let proven = XRPLSendEngine(reader: Self.threeOperators(provenFake))
        #expect(await proven.lookup(unsure, chain: .xrpl) == Self.xrplExpired)
        let order = provenFake.calls.map(\.method)
        let firstTx = try #require(order.firstIndex(of: "tx"))
        #expect(order[..<firstTx].filter { $0 == "ledger" }.count == 3 && !order[firstTx...].contains("ledger"))
        // A leitura da ponta falha em todos, ou num dos tres donos: faltou resposta, e com o prazo conhecido e "sem resposta"
        // (a conta segurada, nada muda), nunca "nao conhece", que comecaria os 30 minutos (CI de d025400b, a regra da suite
        // "Veredito negativo sem todos os donos").
        let blind = XRPLSendEngine(reader: Self.threeOperators(try Self.xrpl(validatedLedger: last + 2, headDown: "")))
        #expect(await blind.lookup(unsure, chain: .xrpl) == .noAnswer)
        let oneBlind = XRPLSendEngine(reader: Self.threeOperators(try Self.xrpl(validatedLedger: last + 2, headDown: "segundo")))
        #expect(await oneBlind.lookup(unsure, chain: .xrpl) == .noAnswer)
        guard case .keep(let kept) = UnsureSends.step(unsure, lookup: .noAnswer) else { Issue.record("saiu sem resposta"); return }
        #expect(kept == unsure && UnsureSends.blocks(kept) && kept.unseenSince == nil)
    }

    @Test("XRP Ledger: um dono fora do ar depois do prazo e \"sem resposta\", a conta segurada, nunca o relogio dos 30 minutos")
    func xrplOperatorDown() async throws {
        let last = N.ledger
        let unsure = record(.xrpl, hash: Self.hashA, bound: xrplBound(last), asset: .native(.xrpl))
        // CI de d025400b: o prazo passou, os dois que respondem dizem que nao entra mais, mas o terceiro dono nao responde a
        // busca com o prazo: sem o "todos dizem" nao ha prova, e o veredito negativo sem todos os donos e "sem resposta" (a
        // regra da revisao de 08/12/2026). O c-215 caia na pergunta sem o prazo ("nao conhece", 30 minutos); desfeito.
        let fake = try Self.xrpl(validatedLedger: last + 2, down: "segundo")
        let engine = XRPLSendEngine(reader: Self.threeOperators(fake))
        let answer = await engine.lookup(unsure, chain: .xrpl)
        #expect(answer == .noAnswer)
        #expect(!fake.calls.contains { $0.method == "tx" && $0.params["max_ledger"] == nil })
        guard case .keep(let held) = UnsureSends.step(unsure, lookup: answer) else { Issue.record("saiu sem prova"); return }
        #expect(UnsureSends.blocks(held) && held.unseenSince == nil)
        // c-221 (L1): uma hora depois do `expectedBy` gravado, o silencio nao segura mais: a pergunta sem o prazo, "nao conhece",
        // e o relogio dos 30 minutos comeca. Nunca "falhou".
        let expectedBy = try #require(unsure.bound?.expectedBy)
        let late = XRPLSendEngine(reader: Self.threeOperators(fake), now: { expectedBy.addingTimeInterval(XRPLSendEngine.silenceAfterDeadline + 1) })
        let plain = await late.lookup(unsure, chain: .xrpl)
        #expect(plain == .notFound)
        guard case .keep(let clocked) = UnsureSends.step(unsure, lookup: plain) else { Issue.record("saiu sem prova"); return }
        #expect(UnsureSends.blocks(clocked) && clocked.unseenSince != nil)
        let early = XRPLSendEngine(reader: Self.threeOperators(fake), now: { expectedBy.addingTimeInterval(XRPLSendEngine.silenceAfterDeadline - 60) })
        #expect(await early.lookup(unsure, chain: .xrpl) == .noAnswer)
        // Ninguem responde: sem resposta, como antes (nada muda).
        let silent = XRPLSendEngine(reader: N.reader(try Self.xrpl(validatedLedger: last + 2, down: "")))
        #expect(await silent.lookup(unsure, chain: .xrpl) == .noAnswer)
    }

    @Test("XRP Ledger: o prazo gravado e o LastLedgerSequence dos bytes da ultima transacao assinada")
    func xrplBoundRecorded() async throws {
        let engine = XRPLSendEngine(reader: N.reader(try N.fake()))
        let request = SendRequest(walletID: wallet, chain: .xrpl, asset: .native(.xrpl), account: TestAccounts.xrpl, destination: N.plain, tag: nil,
                                  amount: 1_000_000, sendAll: false, feeLevel: .normal, utxoUsage: nil)
        let plan = try await engine.plan(request)
        let transaction = try #require(plan.transactions.first as? XRPLTransaction)
        let signed = try XRPLTestNetwork.signed(transaction)
        let bound = try #require(await engine.unsureBound(for: plan, signed: [signed], window: .immediate))
        #expect(bound.kind == .xrplLedger && bound.last == UInt64(transaction.lastLedgerSequence))
        #expect(bound.expectedBy == plan.createdAt.addingTimeInterval((20 + 2) * 4 + 15))
        // Na fria, os 150 ledgers dela.
        let cold = try #require(await engine.unsureBound(for: plan, signed: [signed], window: .coldDevice))
        #expect(cold.expectedBy == plan.createdAt.addingTimeInterval((150 + 2) * 4 + 15))
    }

    // MARK: Stellar

    static let ledgerClosed = UInt64(ISO8601DateFormatter().date(from: "2026-09-26T08:03:54Z")!.timeIntervalSince1970)
    static let knownStellarTx = "69178363c4d302d79d513e3bf2e9f19d0464b986514b479fb40babf608e29eb3"
    static let stellarHash = String(repeating: "ab", count: 32)

    func stellarBound(_ maxTime: UInt64) -> UnsureBound {
        UnsureBound(kind: .stellarCloseTime, last: maxTime, knownSince: .now, expectedBy: .now.addingTimeInterval(200))
    }

    static func stellarNetwork() throws -> FakeHTTP {
        let fake = try S.network()
        for host in ["horizon-a.test", "horizon-b.test"] { fake.on("\(host)/transactions/\(Self.stellarHash)", status: 404) }
        return fake
    }

    @Test("Stellar: o ultimo ledger das duas Horizons fechado alem do maxTime e as duas sem a transacao: nao entra mais")
    func stellarProof() async throws {
        let engine = StellarSendEngine(reader: S.reader(try Self.stellarNetwork()))
        // (2) O maxTime passou com a folga no fechamento das duas: solta.
        let gone = record(.stellar, hash: Self.stellarHash, bound: stellarBound(Self.ledgerClosed - StellarSendEngine.absentMargin - 1),
                          asset: .native(.stellar))
        let expired = await engine.lookup(gone, chain: .stellar)
        #expect(expired == .failed(reason: "O prazo venceu antes de a transação entrar num ledger. Nada foi debitado."))
        guard case .dropped = UnsureSends.step(gone, lookup: expired) else { Issue.record("deveria soltar"); return }
        // (1) Dentro da folga, ou antes do maxTime: presa (a regra de antes, "nao conhece").
        for maxTime in [Self.ledgerClosed - 10, Self.ledgerClosed + 600] {
            #expect(await engine.lookup(record(.stellar, hash: Self.stellarHash, bound: stellarBound(maxTime), asset: .native(.stellar)),
                                        chain: .stellar) == .notFound)
        }
        // (1) Uma Horizon atrasada (o ultimo ledger dela fechou antes do maxTime): vale a menor hora, presa.
        let lagging = try Self.stellarNetwork()
        let later = String(decoding: try EngineFixture.data("stellar", "ledgers.json"), as: UTF8.self)
            .replacingOccurrences(of: "2026-09-26T08:03:54Z", with: "2026-09-26T09:03:54Z")
        lagging.on("horizon-a.test/ledgers", data: Data(later.utf8))
        let laggingRecord = record(.stellar, hash: Self.stellarHash, bound: stellarBound(Self.ledgerClosed + 600), asset: .native(.stellar))
        #expect(await StellarSendEngine(reader: S.reader(lagging)).lookup(laggingRecord, chain: .stellar) == .notFound)
        // (1) Uma Horizon fora do ar, na transacao ou no ledger: sem resposta.
        let down = try Self.stellarNetwork()
        down.on("horizon-b.test/transactions/\(Self.stellarHash)", status: 503)
        #expect(await StellarSendEngine(reader: S.reader(down)).lookup(gone, chain: .stellar) == .noAnswer)
        // c-215: a pagina de ledgers fora do ar numa Horizon, e as duas sem a transacao: sem a prova do fechamento, a regra de
        // antes ("nao conhece", os 30 minutos), e nao "sem resposta" enquanto a pagina nao voltar.
        let noClock = try Self.stellarNetwork()
        noClock.on("horizon-b.test/ledgers", status: 503)
        let fallback = await StellarSendEngine(reader: S.reader(noClock)).lookup(gone, chain: .stellar)
        #expect(fallback == .notFound)
        guard case .keep(let held) = UnsureSends.step(gone, lookup: fallback) else { Issue.record("saiu sem prova"); return }
        #expect(UnsureSends.blocks(held) && held.unseenSince != nil)
        // (3) No ledger, mesmo com o prazo passado: envio feito.
        let landed = record(.stellar, hash: Self.knownStellarTx, bound: stellarBound(Self.ledgerClosed - 1_000), asset: .native(.stellar))
        #expect(await engine.lookup(landed, chain: .stellar) == .confirmed)
    }

    @Test("Stellar: o prazo gravado e o maxTime da transacao assinada")
    func stellarBoundRecorded() async throws {
        let engine = StellarSendEngine(reader: S.reader(try S.network()))
        let plan = try await engine.plan(S.request(to: S.plain, amount: 20_000_000))
        let signed = try S.signed(plan)
        let maxTime = try #require((plan.transactions.first as? StellarTransaction)?.tx.timeBounds?.maxTime)
        let bound = try #require(await engine.unsureBound(for: plan, signed: [signed], window: .immediate))
        #expect(bound.kind == .stellarCloseTime && bound.last == maxTime)
        // Bytes que nao sao os do plano: nada e gravado.
        let other = SignedTransaction(chainID: "stellar", raw: signed.raw, encoded: signed.encoded, id: String(repeating: "1", count: 64))
        #expect(await engine.unsureBound(for: plan, signed: [other], window: .immediate) == nil)
    }

    // MARK: O registro e o texto

    @Test("O registro de antes (sem prazo) ainda abre; o novo vai e volta; transmitir de novo nao refaz o prazo")
    func recordCompatibility() throws {
        let old = UnsureSend(wallet: wallet, chainID: "solana", address: "dono", hash: "h", sentAt: Date(timeIntervalSince1970: 1_000),
                             asset: F.sol, amount: 5, recipient: "x")
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        json["bound"] = nil
        let decoded = try JSONDecoder().decode(UnsureSend.self, from: try JSONSerialization.data(withJSONObject: json))
        #expect(decoded == old && decoded.bound == nil)
        let bound = UnsureBound(kind: .solanaBlockHeight, last: 9, blockhash: "abc", readSlot: 3, knownSince: Date(timeIntervalSince1970: 50),
                                expectedBy: Date(timeIntervalSince1970: 170))
        var fresh = old
        fresh.bound = bound
        #expect(try JSONDecoder().decode(UnsureSend.self, from: JSONEncoder().encode(fresh)) == fresh)
        // O "Enviar de novo" grava os mesmos bytes com a hora nova: o prazo e a hora em que o aparelho o conheceu ficam.
        let later = UnsureBound(kind: .solanaBlockHeight, last: 9, blockhash: "abc", readSlot: nil, knownSince: Date(timeIntervalSince1970: 900),
                                expectedBy: Date(timeIntervalSince1970: 1_020))
        var resent = fresh
        resent.sentAt = Date(timeIntervalSince1970: 2_000)
        resent.bound = later
        let list = UnsureSends.recording(resent, in: [fresh])
        #expect(list.count == 1 && list[0].bound == bound && list[0].sentAt == resent.sentAt)
    }

    @Test("O texto do envio segurado diz quanto falta, sem 30 minutos; sem prazo gravado, o texto de antes; a tela o reconhece")
    func blockText() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        func bound(_ left: TimeInterval) -> UnsureBound {
            UnsureBound(kind: .xrplLedger, last: 1, knownSince: now, expectedBy: now.addingTimeInterval(left))
        }
        let xrp = Asset.native(.xrpl)
        let send = record(.xrpl, hash: "b", bound: bound(170), asset: xrp)
        let one = try #require(UnsureBlockText.text([record(.xrpl, hash: "d", bound: bound(50), asset: xrp)], now: now))
        #expect(one == "Um envio anterior desta conta ficou sem resposta da rede. Ele ainda pode entrar por cerca de 1 minuto; assim que a rede confirmar ou esse prazo passar, o app libera sozinho.")
        let three = try #require(UnsureBlockText.text([send], now: now))
        #expect(three == "Um envio anterior desta conta ficou sem resposta da rede. Ele ainda pode entrar por cerca de 3 minutos; assim que a rede confirmar ou esse prazo passar, o app libera sozinho.")
        // A estimativa passou e a prova ainda nao fechou: sem numero, e sem prometer o que nao sabe.
        let passed = try #require(UnsureBlockText.text([send], now: now.addingTimeInterval(600)))
        #expect(passed == "Um envio anterior desta conta ficou sem resposta da rede. O prazo para ele entrar já deve ter passado. O app está conferindo na rede e libera sozinho assim que a rede responder.")
        for text in [one, three, passed] { #expect(!text.contains("30 minutos") && UnsureBlockText.isBlockText(text)) }
        // Um registro sem prazo (de antes, ou de outra rede): o texto de antes, que e o que vale para ele.
        let legacy = try #require(UnsureBlockText.text([send, record(.xrpl, hash: "c", bound: nil, asset: xrp)], now: now))
        #expect(legacy.contains("30 minutos") && UnsureBlockText.isBlockText(legacy))
        #expect(UnsureBlockText.text([], now: now) == nil)
        #expect(!UnsureBlockText.isBlockText("Não foi possível preparar o envio."))
    }

    // MARK: c-218: a troca nunca e bloqueada

    @Test("c-218: a troca sem resposta nao segura nada: nem a troca, nem o envio; o envio sem resposta segura so o envio")
    func swapNeverBlocked() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let xrp = Asset.native(.xrpl)
        let bound = UnsureBound(kind: .xrplLedger, last: 1, knownSince: now, expectedBy: now.addingTimeInterval(170))
        let swap = record(.xrpl, hash: "a", bound: bound, asset: xrp, bought: xrp)
        let send = record(.xrpl, hash: "b", bound: bound, asset: xrp)
        let other = UUID()
        let foreign = UnsureSend(wallet: other, chainID: "xrpl", address: "dono", hash: "c", sentAt: now, asset: xrp, amount: 1, recipient: nil)
        // (a) A troca: a montagem e a assinatura nao tem mais motivo nenhum do registro (o iOS e o Android chamavam
        // `blockedReason` / `motivoDoBloqueio`, que agora so le os envios); com uma troca sem resposta, nada segura.
        let swapsOnly = UnsureSends.holdingSends(in: [swap, foreign], wallet: wallet, chainID: "xrpl", address: "dono")
        #expect(swapsOnly.isEmpty && UnsureBlockText.text(swapsOnly, now: now) == nil)
        // Mesmo se a lista com a troca chegar inteira ao texto do bloqueio, a troca nao vira motivo.
        #expect(UnsureBlockText.text([swap], now: now) == nil)
        // (c) O envio segue segurado pelo envio sem resposta, e so por ele.
        let both = UnsureSends.holdingSends(in: [swap, send], wallet: wallet, chainID: "xrpl", address: "dono")
        #expect(both == [send])
        #expect(UnsureBlockText.text(both, now: now)?.hasPrefix("Um envio anterior desta conta ficou sem resposta da rede.") == true)
        // O registro da troca continua existindo e aparecendo em Pendentes (so o efeito de bloqueio sai).
        #expect(UnsureSends.pending(in: [swap], wallet: wallet, chainID: "xrpl", address: "dono") == [swap] && UnsureSends.shown(swap))
    }

    @Test("c-218: o aviso em cautela, com a variante certa: troca, envio, tempo, prazo passado e registro sem prazo")
    func warningText() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        func bound(_ left: TimeInterval) -> UnsureBound {
            UnsureBound(kind: .solanaBlockHeight, last: 1, blockhash: "x", knownSince: now, expectedBy: now.addingTimeInterval(left))
        }
        let sol = F.sol
        let swap = record(.solana, hash: "a", bound: bound(170), asset: sol, bought: sol)
        let send = record(.solana, hash: "b", bound: bound(50), asset: sol)
        // (b) Na troca, com uma troca sem resposta.
        #expect(UnsureWarningText.text([swap], action: .swap, now: now)
            == "Uma troca anterior desta conta ficou sem resposta da rede e ainda pode entrar por cerca de 3 minutos. Se você trocar de novo agora, as duas podem ser executadas.")
        #expect(UnsureWarningText.text([record(.solana, hash: "e", bound: bound(30), asset: sol, bought: sol)], action: .swap, now: now)
            == "Uma troca anterior desta conta ficou sem resposta da rede e ainda pode entrar por cerca de 1 minuto. Se você trocar de novo agora, as duas podem ser executadas.")
        // Na troca, com um envio sem resposta.
        #expect(UnsureWarningText.text([send], action: .swap, now: now)
            == "Um envio anterior desta conta ficou sem resposta da rede e ainda pode entrar por cerca de 1 minuto. Se você trocar agora, o envio e a troca podem ser executados.")
        #expect(UnsureWarningText.text([record(.solana, hash: "f", bound: bound(400), asset: sol)], action: .swap, now: now)
            == "Um envio anterior desta conta ficou sem resposta da rede e ainda pode entrar por cerca de 7 minutos. Se você trocar agora, o envio e a troca podem ser executados.")
        // A estimativa passou: sem numero.
        #expect(UnsureWarningText.text([swap], action: .swap, now: now.addingTimeInterval(600))
            == "Uma troca anterior desta conta ficou sem resposta da rede. O app ainda está conferindo se ela entrou. Se você trocar de novo agora, as duas podem ser executadas.")
        #expect(UnsureWarningText.text([send], action: .swap, now: now.addingTimeInterval(600))
            == "Um envio anterior desta conta ficou sem resposta da rede. O app ainda está conferindo se ele entrou. Se você trocar agora, o envio e a troca podem ser executados.")
        // Sem prazo gravado: o mesmo, sem o tempo.
        #expect(UnsureWarningText.text([record(.solana, hash: "g", bound: nil, asset: sol, bought: sol)], action: .swap, now: now)
            == "Uma troca anterior desta conta ficou sem resposta da rede. Se você trocar de novo agora, as duas podem ser executadas.")
        // A troca e o envio juntos: o da troca, com o prazo mais longo.
        #expect(UnsureWarningText.text([swap, send], action: .swap, now: now)?.contains("cerca de 3 minutos. Se você trocar de novo agora") == true)
        // No envio, so a troca sem resposta avisa (o envio sem resposta segura o envio, com o texto dele).
        #expect(UnsureWarningText.text([swap, send], action: .send, now: now)
            == "Uma troca anterior desta conta ficou sem resposta da rede e ainda pode entrar por cerca de 3 minutos. Se você enviar agora, a troca e o envio podem ser executados.")
        #expect(UnsureWarningText.text([send], action: .send, now: now) == nil)
        #expect(UnsureWarningText.text([], action: .swap, now: now) == nil)
        // O aviso nao e texto de bloqueio: a tela nunca o trata como motivo.
        for text in [UnsureWarningText.text([swap], action: .swap, now: now), UnsureWarningText.text([send], action: .swap, now: now)] {
            #expect(text.map(UnsureBlockText.isBlockText) == false)
        }
    }

    @Test("c-218: o aviso fica fora do plano: aparecer e sumir nao muda a revisao, e os aceites ficam")
    func warningOutsidePlan() async throws {
        let engine = XRPLSendEngine(reader: N.reader(try N.fake()))
        let request = SendRequest(walletID: wallet, chain: .xrpl, asset: .native(.xrpl), account: TestAccounts.xrpl, destination: N.plain, tag: nil,
                                  amount: 1_000_000, sendAll: false, feeLevel: .normal, utxoUsage: nil)
        let plan = try await engine.plan(request)
        let shown = plan.review
        let now = Date()
        let bound = UnsureBound(kind: .xrplLedger, last: 1, knownSince: now, expectedBy: now.addingTimeInterval(120))
        let swap = record(.xrpl, hash: "a", bound: bound, asset: .native(.xrpl), bought: .native(.xrpl))
        // (d) O aviso aparece (o registro entra) e some (o registro sai): ele e lido do registro, nunca do plano. A revisao
        // montada de novo com o registro dentro ou fora e a mesma, e "os aceites ficam" (`keepsAcknowledgements`) nos dois sentidos.
        let appeared = UnsureWarningText.text([swap], action: .swap, now: now)
        let gone = UnsureWarningText.text([], action: .swap, now: now)
        #expect(appeared != nil && gone == nil)
        let again = try await engine.plan(request).review
        #expect(again.keepsAcknowledgements(of: shown) && shown.keepsAcknowledgements(of: again))
        #expect(!shown.warnings.contains { String(describing: $0).contains("sem resposta") })
    }

    @Test("A EVM nao grava registro nem prazo; a recusa provada (M1) e o \"falhou\" com prova soltam na hora, como antes")
    func unchangedRules() throws {
        let eth = Asset.native(.ethereum)
        let signed = SignedTransaction(chainID: Chain.ethereum.id, raw: [1], encoded: "01", id: "0xabc")
        #expect(!UnsureSends.applies(to: .ethereum))
        #expect(UnsureSends.swap(wallet: wallet, chain: .ethereum, address: "0x1", signed: [signed], sold: eth, amount: 1, bought: eth,
                                 context: nil, bound: nil) == nil)
        let unsure = record(.xrpl, hash: "a", bound: xrplBound(9), asset: .native(.xrpl))
        #expect(UnsureSends.step(unsure, lookup: .failed(reason: "recusada")) == .dropped(reason: "recusada"))
        // Sem resposta, nada muda, com ou sem prazo.
        #expect(UnsureSends.step(unsure, lookup: .noAnswer) == .keep(unsure))
        // A rede conhece a transacao: deixa de segurar a conta (o de antes).
        guard case .keep(let seen) = UnsureSends.step(unsure, lookup: .seen) else { Issue.record("deveria ficar"); return }
        #expect(!UnsureSends.blocks(seen))
    }
}

/// c-220: a troca a mercado na EVM nunca e bloqueada pela fila de nonces; o aviso, e o nonce seguinte ao da fila.
@Suite("Troca na EVM com a fila de nonces: aviso, e o nonce seguinte")
struct EVMQueueWarningTextTests {
    @Test("O texto por caso: nao vista primeiro; o mesmo ativo; a moeda da rede; nada")
    func texts() {
        #expect(EVMQueueWarningText.text(unseen: true, inFlight: ("USDC", false))?.hasPrefix("Uma transação anterior desta conta ainda não apareceu na rede.") == true)
        #expect(EVMQueueWarningText.text(unseen: false, inFlight: ("USDC", false))
            == "Uma transação anterior desta conta com USDC ainda não confirmou. Se você trocar agora, esta troca pode falhar na rede e ainda assim cobrar a taxa.")
        #expect(EVMQueueWarningText.text(unseen: false, inFlight: ("ETH", true))?.contains("ainda vai gastar ETH, pelo menos a taxa") == true)
        #expect(EVMQueueWarningText.text(unseen: false, inFlight: nil) == nil)
    }

    @Test("Com uma transacao em transito que a rede ainda nao viu, o nonce da troca e o seguinte ao dela, nunca o dela")
    func nextFreeNonce() throws {
        let queue = try #require(PendingNonceQueue.trailingRun([(nonce: 7, hash: "0xaa")]))
        let state = EVMNetworkState(chain: .ethereum, pendingNonces: [7, 7], baseFeePerGas: 1, priorityFees: .init(slow: 1, normal: 1, fast: 1),
                                    gasEstimate: 21_000, nativeBalance: 1, destinationHasCode: false).applying(queue)
        #expect(try EVMFeeCalculator.nonce(state) == 8)
    }
}

/// c-221 (auditoria, L2): a troca sem prazo que sai da fila so por uma de baixo perdida vira marca, com o aviso por umas 3 horas.
@Suite("Troca EVM sem prazo tirada da fila: a marca e o aviso")
struct StuckSwapTests {
    @Test("A poda diz quem saiu so por uma de baixo perdida, e nao a perdida")
    func droppedAboveLost() async {
        let now = Date()
        let entries = [
            NonceQueuePruning.Entry(nonce: 5, hash: "0x05", sentAt: now.addingTimeInterval(-120), privateRoute: false),
            NonceQueuePruning.Entry(nonce: 6, hash: "0x06", sentAt: now.addingTimeInterval(-100), privateRoute: false),
        ]
        let result = await NonceQueuePruning.pruned(entries, now: now, settled: { _ in false }, known: { _ in .unknown })
        #expect(result.gone == ["0x05", "0x06"])
        #expect(result.droppedAbove == ["0x06"])
        // Sozinha e perdida: nada acima dela.
        let alone = await NonceQueuePruning.pruned([entries[1]], now: now, settled: { _ in false }, known: { _ in .unknown })
        #expect(alone.gone == ["0x06"] && alone.droppedAbove.isEmpty)
    }

    @Test("A marca: o aviso desta conta por 3 horas, sem repetir, e sai quando o hash aparece minerado")
    func marker() {
        let now = Date()
        let wallet = UUID()
        let marker = StuckSwap(wallet: wallet, chainID: "ethereum", address: "0xAbC", hash: "0x06", at: now)
        let list = StuckSwaps.adding([marker, marker], to: nil, now: now)
        #expect(list?.count == 1)
        #expect(StuckSwaps.warning(list, wallet: wallet, chainID: "ethereum", address: "0xabc", now: now.addingTimeInterval(60))
            == "Uma troca antiga desta conta ficou presa e ainda pode ser executada quando a próxima transação sair, garantindo só o mínimo a receber dela.")
        #expect(StuckSwaps.warning(list, wallet: wallet, chainID: "base", address: "0xabc", now: now) == nil)
        #expect(StuckSwaps.warning(list, wallet: wallet, chainID: "ethereum", address: "0xabc", now: now.addingTimeInterval(StuckSwaps.window + 1)) == nil)
        #expect(StuckSwaps.removing(["0x06"], from: list, now: now) == nil)
        #expect(StuckSwaps.removing(["0x07"], from: list, now: now) == list)
    }
}
