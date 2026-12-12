import EscaliburChains
import EscaliburCore
@testable import EscaliburEngines
import Foundation
import Testing

/// A falta da moeda da taxa no "quanto pode sair" (pedido do dono, 07/12/2026) e de quem e a tag do campo (pentest de 07/12/2026).
@Suite("Falta da moeda da taxa e dono da tag")
struct FeeShortfallTests {
    @Test("Nativo: com saldo livre e nada para sair, o saldo livre e a falta; sem saldo livre, zero como sempre")
    func native() {
        let covered = Spendable.native(maximum: 900, free: 1_000, fee: 100, chain: .near, reserveNote: "r", feeNote: "t")
        #expect(covered.amount == 900 && covered.feeShortfall == nil && covered.reserveNote == "r" && covered.feeNote == "t")
        let short = Spendable.native(maximum: 0, free: 40, fee: 100, chain: .near, reserveNote: "r", feeNote: "t")
        #expect(short.amount == 40 && short.reserveNote == "r" && short.feeNote == nil)
        #expect(short.feeShortfall == FeeShortfall(chain: .near, missing: 60, sendsFeeCoin: true))
        let unknown = Spendable.native(maximum: 0, free: 40, fee: nil, chain: .cardano)
        #expect(unknown.feeShortfall == FeeShortfall(chain: .cardano, missing: nil, sendsFeeCoin: true))
        let empty = Spendable.native(maximum: 0, free: 0, fee: 100, chain: .polkadot, reserveNote: "r", feeNote: "t")
        #expect(empty.amount == 0 && empty.feeShortfall == nil && empty.feeNote == "t")
    }

    @Test("Token: o saldo do token, e quanto falta da moeda da rede quando o motor sabe")
    func token() {
        let short = Spendable.tokenWithoutFee(balance: 5_000_000, chain: .ethereum, needed: 700, available: 200)
        #expect(short.amount == 5_000_000 && short.feeNote == nil)
        #expect(short.feeShortfall == FeeShortfall(chain: .ethereum, missing: 500, sendsFeeCoin: false))
        #expect(Spendable.tokenWithoutFee(balance: 1, chain: .tron).feeShortfall?.missing == nil)
    }

    @Test("Textos: a rede e a moeda certas, o quanto falta para cima, sem travessao e sem gas")
    func texts() {
        let eth = FeeShortfall(chain: .ethereum, missing: BigUInt(412_345_678_900_000), sendsFeeCoin: false)
        #expect(eth.title == "Falta ETH para a taxa")
        #expect(eth.receiveTitle == "Receber ETH")
        #expect(eth.message == "A taxa da rede Ethereum é paga em ETH. Receba ETH nesta carteira para enviar. Faltam cerca de 0,00042 ETH.")
        let sol = FeeShortfall(chain: .solana, tokenAccountFor: "USDC")
        #expect(sol.message == "A taxa da rede Solana e a criação da conta de USDC do destino são pagas em SOL. Receba SOL nesta carteira para enviar.")
        let own = FeeShortfall(chain: .tron, missing: 1_100_000, sendsFeeCoin: true)
        #expect(own.message == "O saldo de TRX não cobre a taxa da rede agora. Faltam cerca de 1,1 TRX.")
        for text in [eth.title, eth.message, sol.message, own.message] {
            #expect(!text.contains("\u{2014}"))
            #expect(!text.lowercased().split(whereSeparator: { !$0.isLetter }).contains("gas"))
        }
        // Para cima: nunca diz menos do que falta.
        #expect(FeeShortfall.roundedUp(1_001) == 1_100 && FeeShortfall.roundedUp(1_100) == 1_100 && FeeShortfall.roundedUp(99) == 99)
    }

    /// A macro nao aceita chamada que muda o valor: a resposta sai antes.
    private func expect(
        _ owner: inout TagOwner, validated: String, embedded: String?, typed: String, chain: Chain, leaves: Bool,
        location: SourceLocation = #_sourceLocation
    ) {
        let answer = owner.settle(validated: validated, embedded: embedded, typed: typed, chain: chain)
        #expect(answer == leaves, sourceLocation: location)
    }

    @Test("Tag do contato: fica com o endereco dele e sai quando o destino validado e outro")
    func tagOwner() {
        var owner = TagOwner()
        // Nada escolhido ainda: o primeiro destino so passa a ser o dono.
        expect(&owner, validated: "rA", embedded: nil, typed: "rA", chain: .xrpl, leaves: false)
        // O mesmo destino de novo (voltar a etapa, um espaco no fim): a tag fica.
        expect(&owner, validated: "rA", embedded: nil, typed: "rA ", chain: .xrpl, leaves: false)
        // Outro endereco colado por cima: a tag de antes sai.
        expect(&owner, validated: "rB", embedded: nil, typed: "rB", chain: .xrpl, leaves: true)
        expect(&owner, validated: "rB", embedded: nil, typed: "rB", chain: .xrpl, leaves: false)
    }

    @Test("Contato escolhido e depois outro endereco: a tag do contato vale para o texto dele, e so para ele")
    func tagOwnerClaim() {
        var owner = TagOwner()
        expect(&owner, validated: "rA", embedded: nil, typed: "rA", chain: .xrpl, leaves: false)
        // O contato traz o endereco e a tag juntos: a validacao que vem em seguida nao apaga a tag dele.
        owner.claim("rContato", chain: .xrpl)
        expect(&owner, validated: "rContato", embedded: nil, typed: "rContato", chain: .xrpl, leaves: false)
        expect(&owner, validated: "rOutro", embedded: nil, typed: "rOutro", chain: .xrpl, leaves: true)
        // O contato cujo endereco nao valida nao deixa a tag para o proximo endereco.
        owner.claim("invalido", chain: .xrpl)
        expect(&owner, validated: "rA", embedded: nil, typed: "rA", chain: .xrpl, leaves: true)
    }

    @Test("X-address: a tag que vem no endereco e dele; a mesma conta sem ela, ou com outra, e outro destino")
    func tagOwnerEmbedded() {
        var owner = TagOwner()
        expect(&owner, validated: "rA", embedded: "5", typed: "XA5", chain: .xrpl, leaves: false)
        expect(&owner, validated: "rA", embedded: nil, typed: "rA", chain: .xrpl, leaves: true)
        expect(&owner, validated: "rA", embedded: "7", typed: "XA7", chain: .xrpl, leaves: true)
        // A mesma conta noutra rede e outro destino.
        expect(&owner, validated: "rA", embedded: "7", typed: "XA7", chain: .stellar, leaves: true)
        owner.reset()
        expect(&owner, validated: "rZ", embedded: nil, typed: "rZ", chain: .xrpl, leaves: false)
    }

    @Test("Minhas carteiras: a primeira regra que barra da o motivo, e so passa quem nao esbarra em nenhuma")
    func ownWalletBlock() {
        func first(signs: Bool = true, account: Bool = true, backup: Bool = true, foreign: Bool = false, checked: Bool = true) -> OwnWalletBlock? {
            OwnWalletBlock.first(signs: signs, hasAccount: account, hasBackup: backup, foreignControl: foreign, controlChecked: checked)
        }
        #expect(first() == nil)
        #expect(first(signs: false) == .watchOnly)
        #expect(first(account: false) == .noAccount)
        #expect(first(backup: false) == .noBackup)
        #expect(first(foreign: true) == .foreignControl)
        #expect(first(checked: false) == .controlUnchecked)
        // Nenhuma combinacao com uma regra quebrada passa.
        for mask in 1..<32 {
            #expect(first(signs: mask & 1 == 0, account: mask & 2 == 0, backup: mask & 4 == 0, foreign: mask & 8 != 0, checked: mask & 16 == 0) != nil)
        }
        #expect(OwnWalletBlock.noBackup.reason == "Confira as palavras desta carteira para receber nela")
        #expect(OwnWalletBlock.watchOnly.reason == "Carteira só de observação")
        #expect(OwnWalletBlock.noAccount.reason == "Sem conta nesta rede")
        #expect(OwnWalletBlock.foreignControl.reason == "Outra chave controla esta conta")
        #expect(OwnWalletBlock.controlUnchecked.reason == "Ainda não conferida nesta rede. Abra a carteira com internet e tente de novo.")
        for block in OwnWalletBlock.allCases { #expect(!block.reason.contains("\u{2014}")) }
    }
}
