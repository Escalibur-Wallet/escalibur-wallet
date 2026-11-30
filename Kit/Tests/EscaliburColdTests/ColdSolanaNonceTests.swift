@testable import EscaliburChains
@testable import EscaliburCold
import EscaliburCore
import Foundation
import Testing

/// A Solana pela Escalibur Cold com o nonce duravel da Escalibur (PEDIDO-FORMATO.md, "Solana (familia 04, sem mudanca no
/// pacote)"): o envio de SOL e o de USDC comecam com o AdvanceNonceAccount desta carteira e usam o valor do nonce no lugar do
/// blockhash; o "Preparar a Solana" cria e inicia a conta. O pacote que o app monta pelo planejador (`SolanaPlanner.build`) e,
/// byte a byte, o dos vetores do firmware (frase de teste, dono 14CCvQ..., destino J3dxNj..., nonce 00 01 ... 1f).
@Suite("Carteira fria: Solana com o nonce da Escalibur")
struct ColdSolanaNonceTests {
    static func key(_ text: String) -> SolanaPublicKey { try! SolanaPublicKey(base58: text) }
    static let owner = key("14CCvQzQzHCVgZM3j9soPnXuJXh1RmCfwLVUcdfbZVBS")
    static let destination = key("J3dxNj7nDRRqRRXuEMynDG57DkZK4jYRuv3Garmb1i99")
    static let usdc = key("EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v")
    static let source = key("Ext5Xs6tE9cFAKozYYhi2FmkrGGBXfSbwnE9rdqQXta")
    static let destinationUSDC = key("13uzUGewpMFAgY62YJMjfY549G17VPuJMqKTXcb3F1Ly")
    static let signer = SolanaOwner(path: DefaultPaths.path(for: .solana), publicKey: owner)

    static let vetorSOL = ("c8d756e70da715d8fdf946e8dd6ba9fcfd677b4f23706e0137b6c3088a74d0c5", "4553435001010400000001670001000001000133038808ac8080800808f5838080080880808080080880808080081294020100030600d1699dcb1811b50bb0055f13044463128242e37a463b52f6c97a1f6eef88adcf2a6eb17b7e83c8d31431e3ee0d44928f2927bfb8f79d9569bead2391520878fd439fccb66727f289c5c6de3bc4a8fe5dd5d77770bc8ff15c3eeedcb14af3fc00000000000000000000000000000000000000000000000000000000000000000306466fe5211732ffecadba72c39be7bc8ce5bbc5f7126b2c439b3a4000000006a7d517192c568ee08a845f73d29788cf035c3145b21ab344d8062ea9400000000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f040303010500040400000004000502c201000004000903e803000000000000030200020c0200000015cd5b07000000002800c8d756e70da715d8fdf946e8dd6ba9fcfd677b4f23706e0137b6c3088a74d0c5")
    static let vetorUSDC = ("fb30d3739d1850e3735cce5d72f0b68b77a79dae8b8384c10b69de5d2fb16274", "45534350010104000000021100010000010001dd038808ac8080800808f58380800808808080800808808080800812be030100070b00d1699dcb1811b50bb0055f13044463128242e37a463b52f6c97a1f6eef88ad00bf141dd59e833a3285972c15b5107cc2e8bb1a1d0984f35f752afd1e003fd60393bc2794936d1242ade39af7fb3c4000c483a3097d9c37c1f0864669d00a3fcf2a6eb17b7e83c8d31431e3ee0d44928f2927bfb8f79d9569bead239152087800000000000000000000000000000000000000000000000000000000000000000306466fe5211732ffecadba72c39be7bc8ce5bbc5f7126b2c439b3a4000000006a7d517192c568ee08a845f73d29788cf035c3145b21ab344d8062ea940000006ddf6e1d765a193d9cbe146ceeb79ac1cb485ed5f5b37913a8cf5857eff00a98c97258f4e2489f1bb3d1029148e0d830b5a1399daff1084048e7bd8dbe9f859c6fa7af3bedbad3a3d65f36aabc97431b1bbe4c2d2f6e0e47ca60203452f5d61fd439fccb66727f289c5c6de3bc4a8fe5dd5d77770bc8ff15c3eeedcb14af3fc000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f050403030600040400000005000502409c000005000903e803000000000000080600010a09040701010704020901000a0ca025260000000000062800fb30d3739d1850e3735cce5d72f0b68b77a79dae8b8384c10b69de5d2fb16274")
    static let vetorPreparar = ("1e3506c33aa3674f6596aa24ed02eda0735b5235be7ab9cb9a746aa5bdcb993b", "4553435001010400000001e900010000010001b5038808ac8080800808f5838080080880808080080880808080081296030100040600d1699dcb1811b50bb0055f13044463128242e37a463b52f6c97a1f6eef88adcf2a6eb17b7e83c8d31431e3ee0d44928f2927bfb8f79d9569bead239152087800000000000000000000000000000000000000000000000000000000000000000306466fe5211732ffecadba72c39be7bc8ce5bbc5f7126b2c439b3a4000000006a7d517192c568ee08a845f73d29788cf035c3145b21ab344d8062ea940000006a7d517192c5c51218cc94c3d4af17f58daee089ba1fd44e3dbd98a000000000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f2004030005021027000003000903e80300000000000002030001006d0300000000d1699dcb1811b50bb0055f13044463128242e37a463b52f6c97a1f6eef88ad1100000000000000657363616c696275722d6e6f6e63652d310017160000000000500000000000000000000000000000000000000000000000000000000000000000000000000000000203010405240600000000d1699dcb1811b50bb0055f13044463128242e37a463b52f6c97a1f6eef88ad28001e3506c33aa3674f6596aa24ed02eda0735b5235be7ab9cb9a746aa5bdcb993b")

    static let vetorPrepararOcupada = ("81ee039877301ea1d5b23fb6207a007a33ff8d46c97ec7ccbcffa2b0462d0544", "4553435001010400000001f100010000010001bd038808ac8080800808f583808008088080808008088080808008129e030100040600d1699dcb1811b50bb0055f13044463128242e37a463b52f6c97a1f6eef88adcf2a6eb17b7e83c8d31431e3ee0d44928f2927bfb8f79d9569bead239152087800000000000000000000000000000000000000000000000000000000000000000306466fe5211732ffecadba72c39be7bc8ce5bbc5f7126b2c439b3a4000000006a7d517192c568ee08a845f73d29788cf035c3145b21ab344d8062ea940000006a7d517192c5c51218cc94c3d4af17f58daee089ba1fd44e3dbd98a000000000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f2005030005021027000003000903e803000000000000020200010c02000000ff1616000000000002020100650900000000d1699dcb1811b50bb0055f13044463128242e37a463b52f6c97a1f6eef88ad1100000000000000657363616c696275722d6e6f6e63652d31500000000000000000000000000000000000000000000000000000000000000000000000000000000203010405240600000000d1699dcb1811b50bb0055f13044463128242e37a463b52f6c97a1f6eef88ad280081ee039877301ea1d5b23fb6207a007a33ff8d46c97ec7ccbcffa2b0462d0544")
    /// So a mensagem (o `serialized_tx`, 385 B): o firmware publica este sem o pacote.
    static let mensagemPrepararOcupadaSemDeposito = "0100040600d1699dcb1811b50bb0055f13044463128242e37a463b52f6c97a1f6eef88adcf2a6eb17b7e83c8d31431e3ee0d44928f2927bfb8f79d9569bead239152087800000000000000000000000000000000000000000000000000000000000000000306466fe5211732ffecadba72c39be7bc8ce5bbc5f7126b2c439b3a4000000006a7d517192c568ee08a845f73d29788cf035c3145b21ab344d8062ea940000006a7d517192c5c51218cc94c3d4af17f58daee089ba1fd44e3dbd98a000000000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f2003030005021027000002020100650900000000d1699dcb1811b50bb0055f13044463128242e37a463b52f6c97a1f6eef88ad1100000000000000657363616c696275722d6e6f6e63652d31500000000000000000000000000000000000000000000000000000000000000000000000000000000203010405240600000000d1699dcb1811b50bb0055f13044463128242e37a463b52f6c97a1f6eef88ad"

    static func state(blockhash: [UInt8], nonce: [UInt8]?) throws -> SolanaNetworkState {
        SolanaNetworkState(
            recentBlockhash: try SolanaBlockhash(bytes: blockhash), lastValidBlockHeight: 1_000, currentBlockHeight: 900, fetchedAt: .now,
            balance: 10_000_000_000, rentExemptMinimum: 890_880, suggestedComputeUnitPrice: 1_000,
            durableNonce: try nonce.map { try SolanaBlockhash(bytes: $0) }
        )
    }

    /// O pacote do vetor do firmware (`vetores_pedido.json`, com `chunkify = false` desde 27/11/2026), byte a byte, e o
    /// pedido_id dele.
    static func check(_ transaction: SolanaTransaction, display: String, vetor: (String, String)) throws {
        let order = try ColdSolanaOrder.build(transaction, display: ColdOrderDisplay(amount: 0, assetID: Chain.solana.id, destination: display, fee: 0))
        let pacote = try ColdOrderWire.package(order)
        #expect(Hex.encode(pacote) == vetor.1)
        #expect(Hex.encode(ColdOrderWire.orderID(pacote)) == vetor.0)
    }

    @Test("Envio de SOL: o planejador poe o AdvanceNonceAccount na frente e o pacote e o do vetor solana_nonce_sol")
    func envioSOL() throws {
        let nonce = Array(UInt8(0)..<32)
        let tx = try SolanaPlanner.build(
            instructions: [SolanaComputeBudgetInstruction.setComputeUnitLimit(450), SolanaComputeBudgetInstruction.setComputeUnitPrice(microLamports: 1_000),
                           SolanaSystemInstruction.transfer(from: Self.owner, to: Self.destination, lamports: 123_456_789)],
            owner: Self.signer, network: try Self.state(blockhash: Array(repeating: 7, count: 32), nonce: nonce),
            policy: SolanaVerificationPolicy(owner: Self.owner, allowedPrograms: [.computeBudget, .system], allowedRecipients: [Self.destination],
                                             durableNonce: .advance)
        )
        #expect(tx.message.recentBlockhash.bytes == nonce && tx.lastValidBlockHeight == .max)
        try Self.check(tx, display: Self.destination.base58, vetor: Self.vetorSOL)
    }

    @Test("Envio de USDC criando a conta do destino: o pacote e o do vetor solana_nonce_usdc, sem token_accounts_infos")
    func envioUSDC() throws {
        let tx = try SolanaPlanner.build(
            instructions: [
                SolanaComputeBudgetInstruction.setComputeUnitLimit(40_000), SolanaComputeBudgetInstruction.setComputeUnitPrice(microLamports: 1_000),
                SolanaAssociatedTokenInstruction.createIdempotent(payer: Self.owner, associatedAccount: Self.destinationUSDC, owner: Self.destination,
                                                                  mint: Self.usdc, tokenProgram: .token),
                SolanaTokenInstruction.transferChecked(tokenProgram: .token, source: Self.source, mint: Self.usdc, destination: Self.destinationUSDC,
                                                       owner: Self.owner, amount: 2_500_000, decimals: 6),
            ],
            owner: Self.signer, network: try Self.state(blockhash: Array(repeating: 7, count: 32), nonce: Array(UInt8(0)..<32)),
            policy: SolanaVerificationPolicy(owner: Self.owner, allowedPrograms: [.computeBudget, .system, .token, .associatedToken],
                                             allowedRecipients: [Self.destinationUSDC], durableNonce: .advance)
        )
        #expect(ColdSolanaOrder.tokenAccountInfo(tx.message, recipient: Self.destination.base58) == nil)
        try Self.check(tx, display: Self.destination.base58, vetor: Self.vetorUSDC)
    }

    @Test("Preparar a Solana: as duas instrucoes da conta de nonce com blockhash recente dao o vetor solana_preparar")
    func preparar() throws {
        let tx = try SolanaPlanner.build(
            instructions: [SolanaComputeBudgetInstruction.setComputeUnitLimit(10_000), SolanaComputeBudgetInstruction.setComputeUnitPrice(microLamports: 1_000)]
                + SolanaDurableNonce.prepareInstructions(owner: Self.owner, lamports: 1_447_680),
            owner: Self.signer, network: try Self.state(blockhash: Array(UInt8(1)...32), nonce: nil),
            policy: SolanaVerificationPolicy(owner: Self.owner, allowedPrograms: [.computeBudget, .system], allowedRecipients: [], durableNonce: .prepare)
        )
        #expect(tx.lastValidBlockHeight == 1_000)
        try Self.check(tx, display: SolanaDurableNonce.address(owner: Self.owner).base58, vetor: Self.vetorPreparar)
    }

    @Test("Preparar com a conta de nonce ja com saldo: Transfer que completa, AllocateWithSeed e Initialize dao o vetor solana_preparar_ocupada")
    func prepararOcupada() throws {
        let tx = try SolanaPlanner.build(
            instructions: [SolanaComputeBudgetInstruction.setComputeUnitLimit(10_000), SolanaComputeBudgetInstruction.setComputeUnitPrice(microLamports: 1_000)]
                + SolanaDurableNonce.prepareOccupiedInstructions(owner: Self.owner, topUp: 1_447_679),
            owner: Self.signer, network: try Self.state(blockhash: Array(UInt8(1)...32), nonce: nil),
            policy: SolanaVerificationPolicy(owner: Self.owner, allowedPrograms: [.computeBudget, .system], allowedRecipients: [], durableNonce: .prepare)
        )
        try Self.check(tx, display: SolanaDurableNonce.address(owner: Self.owner).base58, vetor: Self.vetorPrepararOcupada)
    }

    @Test("Preparar com saldo que ja basta: sem Transfer, a mensagem e a do vetor solana_preparar_ocupada_sem_deposito")
    func prepararOcupadaSemDeposito() throws {
        let tx = try SolanaPlanner.build(
            instructions: [SolanaComputeBudgetInstruction.setComputeUnitLimit(10_000)]
                + SolanaDurableNonce.prepareOccupiedInstructions(owner: Self.owner, topUp: 0),
            owner: Self.signer, network: try Self.state(blockhash: Array(UInt8(1)...32), nonce: nil),
            policy: SolanaVerificationPolicy(owner: Self.owner, allowedPrograms: [.computeBudget, .system], allowedRecipients: [], durableNonce: .prepare)
        )
        #expect(Hex.encode(tx.messageBytes) == Self.mensagemPrepararOcupadaSemDeposito)
    }

    @Test("Deposito do Preparar: o maior de dois provedores, ate o dobro do conhecido; divergencia maior recusa")
    func depositoDeDoisProvedores() throws {
        #expect(try SolanaPlanner.nonceDeposit([1_447_680, 1_447_680]) == 1_447_680)
        #expect(try SolanaPlanner.nonceDeposit([1_447_680, 1_500_000]) == 1_500_000)
        #expect(try SolanaPlanner.nonceDeposit([2_000_000, 2_895_360]) == 2_895_360)
        for ruim: [BigUInt] in [[1_447_680], [0, 1_447_680], [1_447_680, 2_895_361], [700_000, 1_447_680], [9_000_000, 9_000_000]] {
            #expect(throws: SolanaPlanError.nonceRentDisagreement, "\(ruim)") { try SolanaPlanner.nonceDeposit(ruim) }
        }
    }

    @Test("Planejador do Preparar com saldo: completa so o que falta, ou nenhum deposito novo")
    func planejadorOcupada() throws {
        let recente = try Self.state(blockhash: Array(repeating: 7, count: 32), nonce: nil)
        let completa = try SolanaPlanner.planPrepareNonce(walletID: UUID(), owner: Self.signer, deposit: 1_447_680, existing: 1, network: recente)
        #expect(completa.review.outgoing?.amount == 1_447_679)
        #expect(completa.review.lines.contains { $0.label == "Completa a conta de nonce" && $0.role == .deposit })
        #expect(completa.review.lines.filter { $0.role == .deposit }.count == 1)
        let basta = try SolanaPlanner.planPrepareNonce(walletID: UUID(), owner: Self.signer, deposit: 1_447_680, existing: 2_000_000, network: recente)
        #expect(basta.review.outgoing?.amount == 0)
        #expect(basta.review.lines.contains { $0.value == "Nenhum depósito novo, a conta de nonce já tem saldo" })
        let tx = try #require(basta.transactions.first as? SolanaTransaction)
        // Sem Transfer: so as duas do System (Allocate e Initialize).
        let system = tx.message.instructions.filter { tx.message.staticAccountKeys[Int($0.programIDIndex)] == SolanaProgramID.system }
        #expect(system.map { $0.data.first } == [9, 6])
    }

    @Test("Token para conta que ja existe: a abertura leva token_accounts_infos com a carteira do destino; conta que nao e a associada, nada")
    func contaDoDestino() throws {
        let transfer = SolanaTokenInstruction.transferChecked(tokenProgram: .token, source: Self.source, mint: Self.usdc, destination: Self.destinationUSDC,
                                                              owner: Self.owner, amount: 2_500_000, decimals: 6)
        let tx = try SolanaPlanner.build(
            instructions: [SolanaComputeBudgetInstruction.setComputeUnitLimit(40_000), transfer],
            owner: Self.signer, network: try Self.state(blockhash: Array(repeating: 7, count: 32), nonce: Array(UInt8(0)..<32)),
            policy: SolanaVerificationPolicy(owner: Self.owner, allowedPrograms: [.computeBudget, .system, .token],
                                             allowedRecipients: [Self.destinationUSDC], durableNonce: .advance)
        )
        let info = try #require(ColdSolanaOrder.tokenAccountInfo(tx.message, recipient: Self.destination.base58))
        #expect(info == ColdSolanaOrder.TokenAccountInfo(base: Self.destination, program: .token, mint: Self.usdc, account: Self.destinationUSDC))
        let order = try ColdSolanaOrder.build(tx, display: ColdOrderDisplay(amount: 2_500_000, assetID: "x", destination: Self.destination.base58, fee: 0))
        let abertura = try ProtoReader(order.opening.payload)
        let adicional = try ProtoReader(try #require(try abertura.bytes(3)))
        let entrada = try ProtoReader(try #require(try adicional.bytes(1)))
        #expect(try entrada.string(1) == Self.destination.base58)
        #expect(try entrada.string(2) == SolanaProgramID.token.base58)
        #expect(try entrada.string(3) == Self.usdc.base58)
        #expect(try entrada.string(4) == Self.destinationUSDC.base58)
        #expect(try abertura.bool(5) == false)
        // Outra carteira na revisao: a conta nao e a associada dela, e o app nao manda nada (o aparelho mostraria a conta de token).
        #expect(ColdSolanaOrder.tokenAccountInfo(tx.message, recipient: Self.owner.base58) == nil)
    }

    @Test("Sem o nonce na politica da fria, o planejador nao monta: o avanco tem de ser a primeira acao")
    func semAvanco() throws {
        #expect(throws: SolanaPlanError.verificationFailed(.durableNonceFirstInstruction)) {
            try SolanaPlanner.build(
                instructions: [SolanaSystemInstruction.transfer(from: Self.owner, to: Self.destination, lamports: 1_000)],
                owner: Self.signer, network: try Self.state(blockhash: Array(repeating: 7, count: 32), nonce: nil),
                policy: SolanaVerificationPolicy(owner: Self.owner, allowedPrograms: [.system], allowedRecipients: [Self.destination], durableNonce: .advance)
            )
        }
        // Dois envios de SOL junto com o nonce: recusa (o aparelho tambem recusa).
        #expect(throws: SolanaPlanError.verificationFailed(.durableNonce)) {
            try SolanaPlanner.build(
                instructions: [SolanaSystemInstruction.transfer(from: Self.owner, to: Self.destination, lamports: 1_000),
                               SolanaSystemInstruction.transfer(from: Self.owner, to: Self.destination, lamports: 2_000)],
                owner: Self.signer, network: try Self.state(blockhash: Array(repeating: 7, count: 32), nonce: Array(UInt8(0)..<32)),
                policy: SolanaVerificationPolicy(owner: Self.owner, allowedPrograms: [.system], allowedRecipients: [Self.destination], durableNonce: .advance)
            )
        }
    }

    @Test("Planejador: com o nonce, SOL e o Preparar; deposito acima de 0,01 SOL recusa")
    func planejador() throws {
        let nonce = Array(UInt8(0)..<32)
        let comNonce = try Self.state(blockhash: Array(repeating: 7, count: 32), nonce: nonce)
        let plan = try SolanaPlanner.planSendSOL(walletID: UUID(), owner: Self.signer, to: Self.destination.base58, lamports: 1_000_000,
                                                 destination: .system(lamports: 1_000_000), network: comNonce)
        let tx = try #require(plan.transactions.first as? SolanaTransaction)
        #expect(tx.message.recentBlockhash.bytes == nonce && tx.lastValidBlockHeight == .max)
        #expect(SolanaDurableNonce.isEscaliburAdvance(tx.message.instructions[0].data, accounts: tx.message.instructions[0].accountIndexes.map {
            tx.message.staticAccountKeys[Int($0)]
        }, owner: Self.owner, isFirst: true))
        // Sem simulacao: o limite padrao mais o avanco.
        #expect(try SolanaPlanner.computeUnits(comNonce, default: SolanaPlanner.solTransferComputeUnits)
            == SolanaPlanner.solTransferComputeUnits + SolanaPlanner.advanceNonceComputeUnits)

        let recente = try Self.state(blockhash: Array(repeating: 7, count: 32), nonce: nil)
        let preparo = try SolanaPlanner.planPrepareNonce(walletID: UUID(), owner: Self.signer, deposit: 1_447_680, network: recente)
        #expect(preparo.review.recipient == SolanaDurableNonce.address(owner: Self.owner).base58 && preparo.review.title == "Preparar a Solana")
        #expect(throws: SolanaPlanError.nonceDepositOutOfRange(10_000_001)) {
            try SolanaPlanner.planPrepareNonce(walletID: UUID(), owner: Self.signer, deposit: 10_000_001, network: recente)
        }
        #expect(throws: SolanaPlanError.nonceDepositOutOfRange(0)) {
            try SolanaPlanner.planPrepareNonce(walletID: UUID(), owner: Self.signer, deposit: 0, network: recente)
        }
    }
}
