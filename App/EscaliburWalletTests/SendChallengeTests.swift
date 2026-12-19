import EscaliburChains
import EscaliburCore
import EscaliburKeys
import EscaliburNetwork
import Foundation
import Testing
@testable import EscaliburWallet

/// Com um desafio do destino na tela, o campo do endereco colado some: a resposta (o fim do
/// ID de um M, o trecho escondido) se leria nele. "Editar" desfaz o desafio e devolve o
/// campo, vazio (segunda revisao dos enderecos parecidos).
@MainActor
struct SendChallengeTests {
    static let wallet: WalletMeta = {
        let account = DerivedAccount(chainID: "stellar", path: DefaultPaths.path(for: .stellar),
                                     address: "GA7QYNF7SOWQ3GLR2BGMZEHXAVIRZA4KVWLTJJFC7MGXUA74P7UJVSGZ", publicKey: [UInt8](repeating: 2, count: 32), accountXPub: nil)
        return WalletMeta(id: UUID(), name: "Teste", kind: .phrase(wordCount: 12), origin: .created, createdAt: Date(timeIntervalSince1970: 1_790_000_000),
                          accounts: [account], fingerprint: nil, hasPassphrase: false)
    }()

    static let key = [UInt8](repeating: 0x5A, count: 32)
    static let mine = StellarKey.muxedAddress(publicKey: key, id: 1_234_567)
    static let attacker = StellarKey.muxedAddress(publicKey: key, id: 7_654_321)

    @Test func fieldHidesWhileAChallengeIsOnScreen() {
        let model = SendModel(wallet: Self.wallet, holding: nil)
        model.destinationText = Self.attacker
        model.destination = Address.Destination(address: Self.attacker, tag: nil)
        // Endereco valido sem desafio: o campo fica.
        #expect(!model.challengeOnScreen)

        // O ID trocado: o campo some, e a resposta nao esta na tela.
        model.otherID = AddressPoisoning.sameAccountOtherID(Self.attacker, among: [Self.mine], chain: .stellar)
        #expect(model.otherID != nil && model.challengeOnScreen)
        #expect(!model.lookalikeCleared)
        model.otherIDCheck = "7654321"
        #expect(model.lookalikeCleared && model.challengeOnScreen)

        // "Editar": o desafio sai com o endereco, e o campo volta vazio.
        model.tagText = "99"
        model.editDestination()
        #expect(!model.challengeOnScreen && model.destinationText.isEmpty && model.destination == nil)
        #expect(model.otherID == nil && model.otherIDCheck.isEmpty && model.tagText.isEmpty)
    }

    @Test func blindAndLookalikeChallengesHideTheFieldToo() {
        let model = SendModel(wallet: Self.wallet, holding: nil)
        model.destination = Address.Destination(address: Self.attacker, tag: nil)
        model.blindSource = Self.attacker
        model.blindSegment = AddressPoisoning.blindSegment(Self.attacker, chain: .stellar)
        #expect(model.challengeOnScreen)
        model.blindSegment = nil
        model.lookalike = Self.mine
        #expect(model.challengeOnScreen)
        // Sem destino valido nao ha desafio, nem campo escondido.
        model.destination = nil
        #expect(!model.challengeOnScreen)
    }

    /// O endereco parecido, na familia EVM, compara com o que o dono conhece em todas as redes EVM (o endereco e o mesmo),
    /// esta rede primeiro; nas outras familias, so a propria rede (revisao de 01/12/2026).
    @Test func lookalikePoolSpansEveryEVMNetwork() {
        let evm = KnownAddress.sameAddressChainIDs(.base)
        #expect(evm.first == Chain.base.id)
        #expect(Set(evm) == Set(Chain.evmChains.map(\.id)))
        #expect(evm.count == Chain.evmChains.count)
        #expect(KnownAddress.sameAddressChainIDs(.stellar) == [Chain.stellar.id])
        #expect(KnownAddress.sameAddressChainIDs(.solana) == [Chain.solana.id])
    }

    /// O endereco parecido do motor, igual ao da tela ja na lista da revisao: sai, para o aviso nao aparecer duas vezes. Parecido
    /// de outro endereco, sem o da tela, sem rede ou com endereco que nao se le na rede: fica. Os outros avisos do motor nunca
    /// saem por isso (revisoes de 02/12/2026).
    @Test func engineLookalikeSkippedWhenScreenShowedOne() {
        let known = "0x52908400098527886E0F7030069857D2E4169EE7"
        #expect(SendStages.duplicatesScreenLookalike(.lookalikeAddress(known: known), screenLookalike: known, chain: .ethereum))
        // EVM: so a caixa difere, a mesma conta.
        #expect(SendStages.duplicatesScreenLookalike(.lookalikeAddress(known: known), screenLookalike: known.lowercased(), chain: .ethereum))
        #expect(SendStages.duplicatesScreenLookalike(.lookalikeAddress(known: known), screenLookalike: known, chain: .base))
        // Parecido com outro endereco: os dois avisos ficam.
        #expect(!SendStages.duplicatesScreenLookalike(.lookalikeAddress(known: known), screenLookalike: "0x8617E340B3D01FA5F11F306F4090FD50E238070D", chain: .ethereum))
        #expect(!SendStages.duplicatesScreenLookalike(.lookalikeAddress(known: known), screenLookalike: nil, chain: .ethereum))
        #expect(!SendStages.duplicatesScreenLookalike(.lookalikeAddress(known: known), screenLookalike: known, chain: nil))
        // Endereco que nao se le na rede: nunca esconde, mesmo com o texto igual.
        #expect(!SendStages.duplicatesScreenLookalike(.lookalikeAddress(known: "nao-e-endereco"), screenLookalike: "nao-e-endereco", chain: .ethereum))
        #expect(!SendStages.duplicatesScreenLookalike(.firstSendToAddress, screenLookalike: known, chain: .ethereum))
        #expect(!SendStages.duplicatesScreenLookalike(.destinationIsContract, screenLookalike: known, chain: .ethereum))
    }
}

/// A busca de Receber e do Mercado com moedas cujo contrato ja esta na carteira (revisao de 02/12/2026): o token da lista (o
/// USDT0 e o XAUt0 verdadeiros) era recusado pelo `CustomToken.kind` (`alreadyListed`) e caia no "ainda nao recebe, nao envie".
@MainActor
struct ReceiveCatalogTests {
    static func coin(_ networks: [(String, String)], id: String = "teste") throws -> CatalogCoin {
        let json: [String: Any] = [
            "id": id, "symbol": "TST", "name": "Teste", "hasNotice": false,
            "networks": networks.map { ["chainID": $0.0, "contract": $0.1] },
        ]
        return try JSONDecoder().decode(CatalogCoin.self, from: JSONSerialization.data(withJSONObject: json))
    }

    static let ethereum = Chain.find("ethereum")!
    static let arbitrum = Chain.find("arbitrum")!
    static let usdtEthereum = "0xdac17f958d2ee523a2206206994597c13d831ec7"
    static let usdtArbitrum = "0xfd086bc7cd5c481dcc9c85ebe478a1c0b69fcbb9"

    @Test func listedContractIsAlreadyInTheWallet() throws {
        let coin = try Self.coin([("ethereum", Self.usdtEthereum), ("arbitrum", Self.usdtArbitrum)])
        // O caminho da moeda nova recusa o contrato da lista...
        #expect(ReceiveSheet.catalogAsset(coin, coin.networks[0]) == nil)
        // ...e ele volta como o token da lista.
        let listed = try #require(ReceiveSheet.listedAsset(coin.networks[0]))
        #expect(listed.isVerified)
        #expect(listed.coingeckoID == "tether")

        let receivable = TokenRegistry.assets(on: Self.ethereum) + TokenRegistry.assets(on: Self.arbitrum)
        let existing = ReceiveSheet.existingAssets(coin, accounts: ["ethereum", "arbitrum"], receivable: receivable)
        #expect(existing.count == 2)
        #expect(existing.allSatisfy { $0.isVerified })
        // Todas as redes sao da lista, de uma moeda so: abre a moeda verificada, com as redes dela.
        let verified = try #require(ReceiveSheet.verifiedCoin(existing, in: ReceiveCoin.group(receivable)))
        #expect(verified.coingeckoID == "tether")
        #expect(Set(existing.map(\.id)).isSubset(of: Set(verified.assets.map(\.id))))
        // Sem conta na rede, nada.
        #expect(ReceiveSheet.existingAssets(coin, accounts: [], receivable: receivable).isEmpty)
    }

    @Test func customAlreadyAddedComesWithTheNewNetwork() throws {
        let base = try #require(Chain.find("base"))
        let custom = "0x1111111111111111111111111111111111111111"
        let fresh = "0x2222222222222222222222222222222222222222"
        let coin = try Self.coin([("base", custom), ("arbitrum", fresh)])
        let kind = try CustomToken.kind(chain: base, address: custom)
        let added = CustomToken.asset(chain: base, kind: kind, symbol: "TST", name: "Teste", decimals: 18)
        let receivable = TokenRegistry.assets(on: base) + TokenRegistry.assets(on: Self.arbitrum) + [added]
        // A rede ja adicionada volta como existente, e a nova continua sendo moeda nova: o seletor mostra as duas.
        let existing = ReceiveSheet.existingAssets(coin, accounts: ["base", "arbitrum"], receivable: receivable)
        #expect(existing.map(\.id) == [added.id])
        #expect(ReceiveSheet.catalogAsset(coin, coin.networks[1]) != nil)
        // Com uma custom no meio, nao e a moeda verificada.
        #expect(ReceiveSheet.verifiedCoin(existing, in: ReceiveCoin.group(receivable)) == nil)
    }
}

/// O campo do valor do envio usa a regra dos campos da troca e do Android (`TradeAmountInput`, 08/12/2026). Colar "0.05" no
/// Brasil nunca vira 5 (caca de bugs do iPhone de 27/10/2026), e o ponto tocado no teclado fisico e o decimal da regiao.
@MainActor
struct SendAmountPasteTests {
    let style = NumberStyle.current
    var other: String { style.decimal == "," ? "." : "," }

    /// O campo do envio: mostra `shown(raw)` e guarda `edited(novo, from: raw, grouped: true)`.
    func field(_ new: String, raw: String = "") -> String { TradeAmountInput.edited(new, from: raw, grouped: true) }

    @Test("Colado com o separador que nao e o da regiao e zero na frente: so pode ser decimal, e nunca vira 5")
    func pastedForeignDecimal() {
        let text = field("0" + other + "05")
        #expect(text == "0" + style.decimal + "05")
        #expect(Fmt.parseAmount(text, decimals: 8) == BigUInt(5_000_000))
        // "1.5" colado no Brasil segue ambiguo: o leitor recusa, e o campo fica em vermelho (pentest final de 07/12/2026).
        let ambiguous = field("1" + other + "5")
        #expect(Fmt.parseAmount(ambiguous, decimals: 8) == nil)
    }

    @Test("Colado so com o milhar da regiao, bem formado: e milhar, como a tela escreve")
    func pastedGroupedWhole() {
        let text = field("1" + style.groupSeparator + "000")
        // Onde o milhar e ponto ou virgula; nas outras regioes o leitor recusa.
        if [".", ","].contains(style.groupSeparator) {
            #expect(Fmt.parseAmount(text, decimals: 2) == BigUInt(100_000))
        } else {
            #expect(Fmt.parseAmount(text, decimals: 2) == nil || style.groupSeparator.allSatisfy(\.isWhitespace))
        }
    }

    @Test("Colado no formato da regiao, com milhar e decimal: o milhar sai")
    func pastedLocalGrouped() {
        guard [".", ","].contains(style.groupSeparator) else { return }
        #expect(field("1" + style.groupSeparator + "234" + style.decimal + "56") == "1234" + style.decimal + "56")
    }

    @Test("Digitando e apagando no fim: o milhar da tela sai, e o numero e o inteiro")
    func typingAndDeleting() {
        var model = ""
        for digit in "10000" { model = field(TradeAmountInput.shown(model) + String(digit), raw: model) }
        #expect(model == "10000")
        model = field(String(TradeAmountInput.shown(model).dropLast()), raw: model)
        #expect(model == "1000")
    }

    @Test("\"1\", \".\", \"5\" no teclado fisico: 1,5 no Brasil (antes o ponto era apagado e o envio virava 15)")
    func typedDotIsTheDecimal() {
        var model = ""
        for key in ["1", ".", "5"] { model = field(TradeAmountInput.shown(model) + key, raw: model) }
        #expect(model == "1" + style.decimal + "5")
        #expect(Fmt.parseAmount(model, decimals: 8) == BigUInt(150_000_000))
        // A virgula tambem, e um segundo separador nao faz nada.
        var comma = ""
        for key in ["1", ",", "5", ".", "2"] { comma = field(TradeAmountInput.shown(comma) + key, raw: comma) }
        #expect(comma == "1" + style.decimal + "52")
    }
}

/// Pentest de 16/12/2026, item b do app: "Renovar todas" assina os planos de todas as redes com a chave raiz aberta uma vez
/// (`PassphraseGate.signEach`). A chave e cada copia dela terminam zeradas em todo caminho, tambem quando um plano falha no meio.
struct SignAllKeyWipeTests {
    final class Seen: @unchecked Sendable { var keys: [SecureBytes] = [] }

    static func rootKey() -> SecureBytes {
        let rk = SecureBytes(capacity: 32)
        for byte in 0..<32 { rk.append(UInt8(byte + 1)) }
        return rk
    }

    @Test("Todos assinados: cada plano antes do ultimo com uma copia, zerada ao fim; o ultimo com a chave; a chave zerada ao sair")
    func everyPathWipes() throws {
        let rk = Self.rootKey()
        let ids = [UUID(), UUID(), UUID()]
        let seen = Seen()
        let out = try PassphraseGate.signEach(ids, id: { $0 }, rootKey: rk) { _, key in
            #expect(key.count == 32)
            seen.keys.append(key)
            return []
        }
        #expect(Set(out.keys) == Set(ids))
        #expect(seen.keys.count == 3 && seen.keys[2] === rk && seen.keys[0] !== rk && seen.keys[1] !== rk)
        #expect(seen.keys.allSatisfy { $0.count == 0 })
    }

    @Test("Um plano falha no meio: o erro sobe, nada assinado sai, e a chave e as copias ficam zeradas")
    func failureMidLoopWipes() {
        let rk = Self.rootKey()
        let ids = [UUID(), UUID(), UUID()]
        let seen = Seen()
        #expect(throws: Signer.Failure.verificationFailed) {
            _ = try PassphraseGate.signEach(ids, id: { $0 }, rootKey: rk) { plan, key in
                seen.keys.append(key)
                if plan == ids[1] { throw Signer.Failure.verificationFailed }
                return []
            }
        }
        #expect(rk.count == 0)
        #expect(seen.keys.count == 2 && seen.keys.allSatisfy { $0.count == 0 })
    }

    @Test("O plano vencido fica de fora do mapa; os outros seguem, e a chave termina zerada")
    func expiredIsSkipped() throws {
        let rk = Self.rootKey()
        let ids = [UUID(), UUID()]
        let out = try PassphraseGate.signEach(ids, id: { $0 }, rootKey: rk) { plan, _ in
            if plan == ids[0] { throw Signer.Failure.expired }
            return []
        }
        #expect(Array(out.keys) == [ids[1]])
        #expect(rk.count == 0)
    }
}

/// Auditoria da folga, L2: a copia da passphrase da folga e conferida de novo logo antes de assinar, dentro da chave aberta.
/// Vencida com a folha do rosto ou do PIN aberta, nada e assinado com ela.
struct GraceDeadlineTests {
    struct Ended: Error {}

    @Test("Sem copia da folga (a passphrase digitada agora) sempre segue; com ela, so antes do prazo, e o prazo exato ja venceu")
    func holdsOnlyBeforeDeadline() {
        #expect(PassphraseGate.graceHolds(until: nil, now: 1_000))
        #expect(PassphraseGate.graceHolds(until: 1_000, now: 999.999))
        #expect(!PassphraseGate.graceHolds(until: 1_000, now: 1_000))
        #expect(!PassphraseGate.graceHolds(until: 1_000, now: 1_300))
        // A copia sem prazo achado vale como vencida (`graceUntil` ausente vira 0).
        #expect(!PassphraseGate.graceHolds(until: 0, now: 1))
    }

    @Test("Renovar todas com a folga vencida na hora de assinar: nenhum plano assinado, a chave e as copias zeradas")
    func expiredGraceSignsNoPlan() {
        let rk = SignAllKeyWipeTests.rootKey()
        let ids = [UUID(), UUID(), UUID()]
        let seen = SignAllKeyWipeTests.Seen()
        let deadline: TimeInterval = 500
        #expect(throws: Ended.self) {
            _ = try PassphraseGate.signEach(ids, id: { $0 }, rootKey: rk) { _, key in
                seen.keys.append(key)
                guard PassphraseGate.graceHolds(until: deadline, now: 501) else { throw Ended() }
                Issue.record("assinou com a copia da folga vencida")
                return []
            }
        }
        #expect(rk.count == 0)
        #expect(seen.keys.count == 1 && seen.keys.allSatisfy { $0.count == 0 })
    }
}
