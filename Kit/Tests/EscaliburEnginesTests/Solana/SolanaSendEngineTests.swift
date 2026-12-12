import EscaliburCore
import EscaliburKeys
import Foundation
import Testing
@testable import EscaliburChains
@testable import EscaliburEngines
@testable import EscaliburNetwork

private typealias F = SolanaEngineFixtures

/// O motor de envio da Solana contra a rede gravada: o plano sai do `SolanaPlanner`
/// de verdade, com o estado gravado, e o motor confere o que so ele ve.
@Suite("Solana: motor de envio")
struct SolanaSendEngineTests {
    let wallet = UUID()

    func engine(balance: BigUInt? = nil) async throws -> (SolanaSendEngine, RecordedSolanaNetwork, SolanaTransferBook) {
        let network = try RecordedSolanaNetwork(balance: try balance ?? F.recordedBalance())
        await network.setTokenState(try F.tolyUSDCState())
        let book = SolanaTransferBook(resendInterval: 0, expiryFloor: 0)
        return (SolanaSendEngine(network: network, book: book), network, book)
    }

    func request(
        _ asset: Asset, to destination: SolanaPublicKey, amount: BigUInt, owner: SolanaPublicKey = F.toly, sendAll: Bool = false,
        tag: String? = nil, chain: Chain = .solana
    ) -> SendRequest {
        SendRequest(
            walletID: wallet, chain: chain, asset: asset, account: F.account(owner), destination: destination.base58, tag: tag,
            amount: amount, sendAll: sendAll, feeLevel: .normal, utxoUsage: nil
        )
    }

    func message(_ body: () async throws -> some Any) async -> String? {
        do {
            _ = try await body()
            return nil
        } catch let SendEngineError.message(text) {
            return text
        } catch {
            Issue.record("erro sem traducao: \(error)")
            return nil
        }
    }

    // MARK: Destino

    @Test("Destino: carteira existente, conta nova com o minimo de ativacao")
    func destinations() async throws {
        let (engine, _, _) = try await engine()
        let wallet = try await engine.destination(F.exchange.base58, chain: .solana)
        #expect(wallet.exists && !wallet.isContract && wallet.activationMinimum == nil && !wallet.requiresTag)
        let fresh = try await engine.destination(F.nova.base58, chain: .solana)
        #expect(!fresh.exists && !fresh.isContract)
        #expect(fresh.activationMinimum == (try F.rent("rpc-rent-0")))
        #expect(fresh.note?.contains("—") == false)
    }

    @Test("Destino: conta de token, programa e mint sao recusados com o motivo")
    func refusedDestinations() async throws {
        let (engine, network, _) = try await engine()
        #expect(await message { try await engine.destination(F.exchangeUSDC.base58, chain: .solana) } == SolanaEngineMessages.tokenAccountDestination)
        #expect(await message { try await engine.destination(SolanaProgramID.jupiterV6.base58, chain: .solana) } == SolanaEngineMessages.programDestination)
        #expect(await message { try await engine.destination(F.usdcMint.base58, chain: .solana) } == SolanaEngineMessages.mintDestination)
        // Mint fora da lista: a rede diz que o dono e o Token Program, sem ser conta de token.
        await network.setAccount(F.nova, .programOwned(owner: SolanaProgramID.token))
        #expect(await message { try await engine.destination(F.nova.base58, chain: .solana) } == SolanaEngineMessages.mintDestination)
        #expect(await message { try await engine.destination("0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045", chain: .solana) }
            == SolanaEngineMessages.text(SolanaEngineProblem.invalidDestination))
        #expect(await message { try await engine.destination(F.exchange.base58, chain: .ethereum) } == SolanaEngineMessages.text(SolanaEngineProblem.wrongChain))
    }

    // MARK: Quanto pode sair

    @Test("SOL: o saldo menos a taxa de um envio e a reserva de rent")
    func spendableSOL() async throws {
        let (engine, _, _) = try await engine()
        let spendable = try await engine.spendable(request(F.sol, to: F.exchange, amount: BigUInt()))
        let state = try F.state(balance: try F.recordedBalance())
        let fee = try SolanaPlanner.sendSOLFee(network: state)
        #expect(spendable.amount == state.balance - fee - state.rentExemptMinimum)
        #expect(spendable.reserveNote?.hasPrefix(SolanaAmountText.sol(state.rentExemptMinimum)) == true)
        #expect(spendable.feeNote?.contains(SolanaAmountText.sol(fee)) == true)
    }

    @Test("SOL: saldo abaixo da taxa mais a reserva, nada a enviar")
    func spendableSOLEmpty() async throws {
        let (engine, _, _) = try await engine(balance: BigUInt(600_000))
        let empty = try await engine.spendable(request(F.sol, to: F.exchange, amount: BigUInt()))
        #expect(empty.amount.isZero && empty.feeShortfall == nil)
    }

    @Test("SOL: saldo fora da reserva menor que a taxa, o saldo livre e a falta em vez de zero")
    func spendableSOLBelowFee() async throws {
        let reserve = try F.state(balance: try F.recordedBalance()).rentExemptMinimum
        let (engine, _, _) = try await engine(balance: reserve + 100)
        let poor = try await engine.spendable(request(F.sol, to: F.exchange, amount: BigUInt()))
        #expect(poor.amount == 100)
        let shortfall = try #require(poor.feeShortfall)
        #expect(shortfall.chain == .solana && shortfall.sendsFeeCoin && shortfall.missing.map { !$0.isZero } == true)
        #expect(poor.reserveNote != nil && poor.feeNote == nil)
    }

    @Test("USDC: o saldo do token, com SOL para a taxa e para a conta de token do destino")
    func spendableToken() async throws {
        let (engine, _, _) = try await engine()
        let balance = try F.tolyUSDCState().source.amount
        let existing = try await engine.spendable(request(F.usdc, to: F.exchange, amount: BigUInt()))
        #expect(existing.amount == balance)
        #expect(existing.feeNote?.hasPrefix("A taxa da rede, até") == true)
        let fresh = try await engine.spendable(request(F.usdc, to: F.nova, amount: BigUInt()))
        #expect(fresh.amount == balance)
        #expect(fresh.feeNote?.contains("criação da conta de USDC do destino") == true)
    }

    @Test("USDC sem SOL para a taxa e para a conta do destino: o saldo do token, com a falta de SOL")
    func spendableTokenWithoutSOL() async throws {
        // Saldo gravado trocado por 0,001 SOL: nao cobre o rent de uma conta de token.
        let (engine, _, _) = try await engine(balance: BigUInt(1_000_000))
        let fresh = try await engine.spendable(request(F.usdc, to: F.nova, amount: BigUInt()))
        #expect(fresh.amount == (try F.tolyUSDCState().source.amount))
        let shortfall = try #require(fresh.feeShortfall)
        #expect(shortfall.chain == .solana && !shortfall.sendsFeeCoin && shortfall.tokenAccountFor == "USDC")
        #expect(shortfall.missing.map { !$0.isZero } == true)
        #expect(shortfall.title == "Falta SOL para a taxa")
        #expect(shortfall.message.hasPrefix("A taxa da rede Solana e a criação da conta de USDC do destino são pagas em SOL. Receba SOL nesta carteira para enviar. Faltam cerca de "))
        #expect(fresh.feeNote == nil)
        // Sem SOL nenhum e destino que ja tem a conta: so a taxa falta.
        let (broke, _, _) = try await self.engine(balance: BigUInt())
        let plain = try await broke.spendable(request(F.usdc, to: F.exchange, amount: BigUInt()))
        #expect(plain.amount == (try F.tolyUSDCState().source.amount))
        #expect(plain.feeShortfall?.tokenAccountFor == nil && plain.feeShortfall?.sendsFeeCoin == false)
        // Destino que ja tem a conta de token: so a taxa, que 0,001 SOL cobre.
        let covered = try await engine.spendable(request(F.usdc, to: F.exchange, amount: BigUInt()))
        #expect(covered.amount == (try F.tolyUSDCState().source.amount) && covered.feeShortfall == nil)
    }

    @Test("Token cujo mint, na rede, tem casas diferentes da lista: recusado")
    func spendableUnverifiedToken() async throws {
        let (engine, network, _) = try await engine()
        // Casas gravadas (6) trocadas por 9.
        await network.setTokenState(try F.tolyUSDCState(decimals: 9))
        #expect(await message { try await engine.spendable(request(F.usdc, to: F.exchange, amount: BigUInt())) }
            == SolanaEngineMessages.text(SolanaEngineProblem.tokenNotVerified))
    }

    // MARK: Plano

    @Test("Plano de SOL: o destino digitado em review.recipient, uma transacao do dono")
    func planSOL() async throws {
        let (engine, _, _) = try await engine()
        let plan = try await engine.plan(request(F.sol, to: F.exchange, amount: BigUInt(1_000_000)))
        #expect(plan.review.kind == .send && plan.chain == .solana && plan.walletID == wallet)
        #expect(plan.review.recipient == F.exchange.base58 && plan.review.recipientTag == nil)
        #expect(plan.review.lines.first { $0.label == "Para" }?.value == F.exchange.base58)
        let transaction = try #require(plan.transactions.first as? SolanaTransaction)
        #expect(transaction.signer == F.toly && transaction.signerPath == DefaultPaths.path(for: .solana))
    }

    @Test("Plano de USDC: recipient e a carteira digitada; a conta de token do destino aparece na revisao")
    func planToken() async throws {
        let (engine, _, _) = try await engine()
        let plan = try await engine.plan(request(F.usdc, to: F.exchange, amount: BigUInt(1_000_000)))
        #expect(plan.review.recipient == F.exchange.base58)
        #expect(plan.review.lines.first { $0.label == "Para" }?.value == F.exchange.base58)
        #expect(plan.review.lines.first { $0.label == "Conta de token do destino" }?.value == F.exchangeUSDC.base58)
        #expect(plan.review.title == "Enviar 1 USDC")

        // Carteira sem conta de USDC: a transacao cria a conta, e o destino continua a carteira.
        let fresh = try await engine.plan(request(F.usdc, to: F.nova, amount: BigUInt(1_000_000)))
        #expect(fresh.review.recipient == F.nova.base58)
        #expect(fresh.review.warnings.contains { if case .activatesAccount = $0 { true } else { false } })
    }

    // MARK: Escalibur Cold: o nonce duravel da Escalibur

    func coldRequest(_ asset: Asset, to destination: SolanaPublicKey, amount: BigUInt) -> SendRequest {
        SendRequest(
            walletID: wallet, chain: .solana, asset: asset, account: F.account(F.toly), destination: destination.base58, tag: nil,
            amount: amount, sendAll: false, feeLevel: .normal, utxoUsage: nil, signingWindow: .coldDevice
        )
    }

    @Test("Fria sem a conta de nonce: nada e montado, e o motivo pede o Preparar a Solana")
    func coldWithoutNonce() async throws {
        let (engine, _, _) = try await engine()
        for asset in [F.sol, F.usdc] {
            #expect(await message { try await engine.plan(coldRequest(asset, to: F.exchange, amount: BigUInt(1_000_000))) }
                == SolanaEngineMessages.text(SolanaEngineProblem.nonceNotPrepared))
        }
        // O envio quente nao le a conta de nonce.
        _ = try await engine.plan(request(F.sol, to: F.exchange, amount: BigUInt(1_000_000)))
    }

    @Test("Fria com a conta de nonce: AdvanceNonceAccount e a primeira instrucao, o blockhash e o valor do nonce, sem altura de validade")
    func coldWithNonce() async throws {
        let (engine, network, _) = try await engine()
        let nonce = try SolanaBlockhash(bytes: Array(0..<32))
        await network.setNonce(nonce)
        let account = SolanaDurableNonce.address(owner: F.toly)
        for asset in [F.sol, F.usdc] {
            let plan = try await engine.plan(coldRequest(asset, to: F.exchange, amount: BigUInt(1_000_000)))
            let transaction = try #require(plan.transactions.first as? SolanaTransaction)
            let message = transaction.message
            #expect(message.recentBlockhash == nonce && transaction.lastValidBlockHeight == .max)
            let first = try #require(message.instructions.first)
            let keys = message.staticAccountKeys
            #expect(keys[Int(first.programIDIndex)] == SolanaProgramID.system && first.data == [4, 0, 0, 0])
            #expect(first.accountIndexes.map { keys[Int($0)] } == [account, SolanaDurableNonce.recentBlockhashesSysvar, F.toly])
            #expect(message.header.numRequiredSignatures == 1 && keys[0] == F.toly)
            // So uma vez: o aparelho recusa o avanco fora da primeira posicao ou repetido.
            #expect(message.instructions.dropFirst().allSatisfy { keys[Int($0.programIDIndex)] != SolanaProgramID.system || $0.data.first != 4 })
        }
    }

    @Test("Preparar a Solana: o plano so cria e inicia a conta de nonce desta carteira, com blockhash recente")
    func coldPrepare() async throws {
        let (_, network, _) = try await engine()
        let plan = try await SolanaColdPreparation.plan(walletID: wallet, account: F.account(F.toly), network: network)
        let transaction = try #require(plan.transactions.first as? SolanaTransaction)
        #expect(plan.review.recipient == SolanaDurableNonce.address(owner: F.toly).base58)
        #expect(plan.review.outgoing?.amount == 1_447_680)
        let recent = try F.state(balance: 1).recentBlockhash
        #expect(transaction.lastValidBlockHeight != .max && transaction.message.recentBlockhash == recent)
        #expect(try await SolanaColdPreparation.status(of: F.account(F.toly), network: network) == .needed)
        // Alguem mandou SOL para o endereco antes: a segunda forma, que so completa o que falta e aloca.
        await network.setNonceBalance(1)
        #expect(try await SolanaColdPreparation.status(of: F.account(F.toly), network: network) == .neededWithBalance)
        let ocupada = try await SolanaColdPreparation.plan(walletID: wallet, account: F.account(F.toly), network: network)
        #expect(ocupada.review.outgoing?.amount == 1_447_679)
        #expect(ocupada.review.lines.contains { $0.label == "Completa a conta de nonce" })
        await network.setNonceBalance(2_000_000)
        let semDeposito = try await SolanaColdPreparation.plan(walletID: wallet, account: F.account(F.toly), network: network)
        #expect(semDeposito.review.outgoing?.amount == 0)
        #expect(semDeposito.review.lines.contains { $0.value == "Nenhum depósito novo, a conta de nonce já tem saldo" })
        await network.setNonce(try SolanaBlockhash(bytes: Array(0..<32)))
        #expect(try await SolanaColdPreparation.status(of: F.account(F.toly), network: network) == .ready)
    }

    @Test("Envio da fria sem resposta: grava o nonce; nonce igual, ainda pode entrar; nonce mudou, o historico decide")
    func coldUnsureNonce() async throws {
        let (engine, network, _) = try await engine()
        let nonce = try SolanaBlockhash(bytes: Array(0..<32))
        await network.setNonce(nonce)
        let plan = try await engine.plan(coldRequest(F.sol, to: F.exchange, amount: BigUInt(1_000_000)))
        let context = try #require(engine.unsureContext(for: plan, window: .coldDevice))
        #expect(context == "nonce:" + nonce.base58)
        #expect(engine.unsureContext(for: plan, window: .immediate) == nil)
        let hot = try await engine.plan(request(F.sol, to: F.exchange, amount: BigUInt(1_000_000)))
        #expect(engine.unsureContext(for: hot, window: .coldDevice) == nil)

        func record(unseenSince: Date? = nil) -> UnsureSend {
            UnsureSend(wallet: wallet, chainID: Chain.solana.id, address: F.toly.base58, hash: "sigfria", sentAt: .now, asset: F.sol,
                       amount: 1_000_000, recipient: F.exchange.base58, unseenSince: unseenSince, context: context)
        }
        #expect(await engine.lookup(record(), chain: .solana) == .stillValid(note: SolanaEngineMessages.nonceStillValid))
        // Outro envio avancou o nonce e as duas fontes nao conhecem a transacao: primeiro "nao conhece", depois anulada.
        await network.setNonce(try SolanaBlockhash(bytes: Array(repeating: 9, count: 32)))
        #expect(await engine.lookup(record(), chain: .solana) == .notFound)
        #expect(await engine.lookup(record(unseenSince: Date().addingTimeInterval(-30)), chain: .solana) == .notFound)
        #expect(await engine.lookup(record(unseenSince: Date().addingTimeInterval(-600)), chain: .solana)
            == .failed(reason: SolanaEngineMessages.nonceVoided))
        // Ela mesma avancou o nonce: as duas fontes a mostram confirmada.
        await network.setStatus("sigfria", recent: nil, history: SolanaSignatureStatus(slot: 10, confirmationStatus: "finalized", error: nil))
        #expect(await engine.lookup(record(), chain: .solana) == .confirmed)
    }

    @Test("Anular pela fria: 1 lamport para a propria conta, com o AdvanceNonceAccount na frente; sem a conta de nonce, nada")
    func coldVoid() async throws {
        let (_, network, _) = try await engine()
        #expect(await message { try await SolanaColdPreparation.planVoid(walletID: wallet, account: F.account(F.toly), network: network) }
            == SolanaEngineMessages.text(SolanaEngineProblem.nonceNotPrepared))
        let nonce = try SolanaBlockhash(bytes: Array(0..<32))
        await network.setNonce(nonce)
        let plan = try await SolanaColdPreparation.planVoid(walletID: wallet, account: F.account(F.toly), network: network)
        let transaction = try #require(plan.transactions.first as? SolanaTransaction)
        let message = transaction.message
        let keys = message.staticAccountKeys
        #expect(message.recentBlockhash == nonce && transaction.lastValidBlockHeight == .max)
        #expect(message.instructions.first?.data == [4, 0, 0, 0])
        let transfer = try #require(message.instructions.last)
        #expect(keys[Int(transfer.programIDIndex)] == SolanaProgramID.system)
        #expect(transfer.accountIndexes.map { keys[Int($0)] } == [F.toly, F.toly])
        #expect(transfer.data == [2, 0, 0, 0] + UInt64(1).littleEndianByteArray)
        #expect(plan.review.recipient == F.toly.base58 && plan.review.outgoing?.amount == 1)
    }

    @Test("Conta de token colada no lugar da carteira: recusada com o motivo, em SOL e em token")
    func tokenAccountDestination() async throws {
        let (engine, _, _) = try await engine()
        for asset in [F.sol, F.usdc] {
            #expect(await message { try await engine.plan(request(asset, to: F.exchangeUSDC, amount: BigUInt(1_000_000))) }
                == SolanaEngineMessages.tokenAccountDestination)
        }
    }

    @Test("Enviar tudo de SOL: o maximo e recalculado com o estado de agora e nunca passa do mostrado")
    func sendAll() async throws {
        let (engine, network, _) = try await engine()
        let shown = try await engine.spendable(request(F.sol, to: F.exchange, amount: BigUInt())).amount
        // O saldo cai 10.000 lamports entre a tela e o plano.
        await network.setBalance(try F.recordedBalance() - BigUInt(10_000))
        let lower = try await engine.plan(request(F.sol, to: F.exchange, amount: shown, sendAll: true))
        #expect(await network.plannedLamports.last == shown - BigUInt(10_000))
        #expect(lower.review.kind == .send)
        // O saldo sobe: vale o que a tela mostrou.
        await network.setBalance(try F.recordedBalance() + BigUInt(10_000))
        _ = try await engine.plan(request(F.sol, to: F.exchange, amount: shown, sendAll: true))
        #expect(await network.plannedLamports.last == shown)
    }

    @Test("Pedido fora do contrato: tag, token fora da lista, mint com outra caixa, conta que nao confere, outra rede")
    func refusedRequests() async throws {
        let (engine, _, _) = try await engine()
        let amount = BigUInt(1_000_000)
        #expect(await message { try await engine.plan(request(F.sol, to: F.exchange, amount: amount, tag: "123")) }
            == SolanaEngineMessages.text(SolanaEngineProblem.tagNotSupported))
        let unlisted = Asset(
            chainID: "solana", kind: .token(contract: "CSRvuL45tXnqYKqk9RXBksuaFQzsamp3ACT5pgEQTVzn"), symbol: "USDC", name: "USD Coin",
            decimals: 6, coingeckoID: nil, isStablecoin: true
        )
        #expect(await message { try await engine.plan(request(unlisted, to: F.exchange, amount: amount)) }
            == SolanaEngineMessages.text(SolanaEngineProblem.assetNotSupported))
        // Base58 distingue maiusculas: o mesmo texto com outra caixa e outro mint.
        let recased = Asset(
            chainID: "solana", kind: .token(contract: F.usdcMint.base58.lowercased()), symbol: "USDC", name: "USD Coin", decimals: 6,
            coingeckoID: "usd-coin", isStablecoin: true
        )
        #expect(await message { try await engine.plan(request(recased, to: F.exchange, amount: amount)) }
            == SolanaEngineMessages.text(SolanaEngineProblem.assetNotSupported))
        // Endereco guardado de uma conta e chave publica de outra.
        let mismatched = SendRequest(
            walletID: wallet, chain: .solana, asset: F.sol,
            account: DerivedAccount(chainID: "solana", path: DefaultPaths.path(for: .solana), address: F.exchange.base58, publicKey: F.toly.bytes, accountXPub: nil),
            destination: F.nova.base58, tag: nil, amount: amount, sendAll: false, feeLevel: .normal, utxoUsage: nil
        )
        #expect(await message { try await engine.plan(mismatched) } == SolanaEngineMessages.text(SolanaEngineProblem.accountMismatch))
        #expect(await message { try await engine.plan(request(F.sol, to: F.exchange, amount: amount, chain: .ethereum)) }
            == SolanaEngineMessages.text(SolanaEngineProblem.wrongChain))
    }

    @Test("Mint da lista com casas trocadas na rede: o planejador so avisa, o motor recusa")
    func unverifiedTokenPlan() async throws {
        let (engine, network, _) = try await engine()
        await network.setTokenState(try F.tolyUSDCState(decimals: 9))
        #expect(await message { try await engine.plan(request(F.usdc, to: F.exchange, amount: BigUInt(1_000_000))) }
            == SolanaEngineMessages.text(SolanaEngineProblem.tokenNotVerified))
    }

    @Test("Recusas do planejador chegam traduzidas: saldo, conta nova abaixo do minimo, valor zero")
    func plannerRefusals() async throws {
        let (engine, _, _) = try await engine(balance: BigUInt(2_000_000))
        #expect(await message { try await engine.plan(request(F.sol, to: F.exchange, amount: BigUInt(5_000_000))) }
            == SolanaEngineMessages.text(SolanaPlanError.insufficientFunds(needed: BigUInt(), available: BigUInt()), .sendSOL))
        #expect(await message { try await engine.plan(request(F.sol, to: F.nova, amount: BigUInt(1_000))) }
            == SolanaEngineMessages.text(SolanaPlanError.belowRentExemptMinimum(minimum: BigUInt()), .sendSOL))
        #expect(await message { try await engine.plan(request(F.sol, to: F.exchange, amount: BigUInt())) } == "Digite um valor maior que zero.")
    }

    // MARK: Transmissao e acompanhamento

    /// Um envio de SOL da chave de teste, planejado pelo motor e assinado aqui.
    func signedSend(_ engine: SolanaSendEngine, network: RecordedSolanaNetwork) async throws -> SignedTransaction {
        await network.setBalance(BigUInt(1_000_000_000))
        let plan = try await engine.plan(request(F.sol, to: F.exchange, amount: BigUInt(10_000_000), owner: try F.testKey()))
        return try F.sign(plan)
    }

    @Test("Transmissao: o id sai dos bytes assinados e o prazo do plano fica lembrado")
    func broadcast() async throws {
        let (engine, network, book) = try await engine()
        let signed = try await signedSend(engine, network: network)
        let id = try await engine.broadcast([signed], chain: .solana)
        let wire = try SolanaWireTransaction(bytes: signed.raw)
        #expect(id == wire.id && id == signed.id)
        #expect(await network.sent == [signed])
        #expect(await book.transfer(id)?.lastValidBlockHeight == (try F.lastValidBlockHeight()))
    }

    @Test("Transmissao: bytes adulterados, id trocado, base64 diferente ou duas transacoes nao saem")
    func broadcastRefusals() async throws {
        let (engine, network, _) = try await engine()
        let signed = try await signedSend(engine, network: network)
        var raw = signed.raw
        raw[raw.count - 1] ^= 0x01  // um byte da mensagem: a assinatura deixa de valer
        let tampered = SignedTransaction(chainID: signed.chainID, raw: raw, encoded: Data(raw).base64EncodedString(), id: signed.id)
        // A assinatura Ed25519 do CryptoKit e sorteada: o id pode ja terminar em "1", e
        // trocar por "1" deixava o id igual ao certo (1 vez em 58, visto no CI).
        let swapped: Character = signed.id.last == "1" ? "2" : "1"
        let wrongID = SignedTransaction(chainID: signed.chainID, raw: signed.raw, encoded: signed.encoded, id: String(signed.id.dropLast()) + String(swapped))
        let wrongEncoding = SignedTransaction(chainID: signed.chainID, raw: signed.raw, encoded: Data(raw).base64EncodedString(), id: signed.id)
        let refused = SolanaEngineMessages.text(SolanaEngineProblem.signedMismatch)
        for bad in [[tampered], [wrongID], [wrongEncoding], [signed, signed], []] {
            #expect(await message { try await engine.broadcast(bad, chain: .solana) } == refused)
        }
        #expect(await network.sent.isEmpty)
    }

    @Test("Transmissao recusada na simulacao do no: mensagem nossa, sem o texto do provedor")
    func broadcastPreflight() async throws {
        let (engine, network, _) = try await engine()
        let signed = try await signedSend(engine, network: network)
        let recorded = try JSONDecoder().decode(RPCErrorEnvelope.self, from: try F.data("rpc-envio-recusado")).error
        // O erro que o transmissor de verdade tira da resposta gravada.
        let failure: any Error
        do {
            _ = try SolanaBroadcaster.receipt(for: signed, outcomes: [("gravado", .failure(recorded))])
            Issue.record("a resposta gravada e uma recusa")
            return
        } catch {
            failure = error
        }
        await network.setSendError(failure)
        let text = await message { try await engine.broadcast([signed], chain: .solana) }
        #expect(text == SolanaEngineMessages.text(SolanaBroadcastError.preflightFailed("")))
        #expect(text?.contains(recorded.message) == false)
    }

    @Test("M1 (revisao de 08/12): o slot da leitura do blockhash vai do plano ao registro e a pergunta; o \"venceu\" nunca sai antes do piso de tempo")
    func expiryNeedsReadSlotAndFloor() async throws {
        let network = try RecordedSolanaNetwork(balance: try F.recordedBalance())
        await network.setTokenState(try F.tolyUSDCState())
        // O piso de verdade (um minuto), e nao o zero dos outros testes.
        let book = SolanaTransferBook(resendInterval: 0)
        let engine = SolanaSendEngine(network: network, book: book)
        let deadline = try F.lastValidBlockHeight()
        let signed = try await signedSend(engine, network: network)
        let id = try await engine.broadcast([signed], chain: .solana)
        let transfer = try #require(await book.transfer(id))
        #expect(transfer.readSlot == 7)
        #expect(abs(transfer.knownSince.timeIntervalSinceNow) < 60)
        // Tudo o que a rede diz fecha "venceu": o prazo passou com folga, os tres dizem que o blockhash nao vale, nenhum
        // historico conhece. Mas o aparelho conhece o blockhash ha segundos: quem diz isso mente a altura. Pendente.
        await network.setHeight(deadline + 1_000)
        await network.setFinalized([deadline + 900, deadline + 900])
        await network.setBlockhashValid([false, false, false])
        #expect(await engine.status(id, chain: .solana) == .pending)
        #expect(await network.blockhashQueries.isEmpty)
        #expect(try await SolanaTransfers.confirmation(id, transfer: transfer, network: network, now: transfer.knownSince.addingTimeInterval(SolanaTransfers.expiryFloor - 1)) == .pending)
        // Passado o piso, a mesma resposta vence, e a pergunta do blockhash leva o slot guardado.
        #expect(try await SolanaTransfers.confirmation(id, transfer: transfer, network: network, now: transfer.knownSince.addingTimeInterval(SolanaTransfers.expiryFloor + 1)) == .expired)
        #expect(await network.validityReadSlots == [7])
        // Transmitir de novo os mesmos bytes nao apaga o slot nem refaz a hora.
        await network.setReadSlot(nil)
        _ = try await engine.broadcast([signed], chain: .solana)
        let again = try #require(await book.transfer(id))
        #expect(again.readSlot == 7 && again.knownSince == transfer.knownSince)
    }

    @Test("B8: a recusa por prazo vencido (\"Blockhash not found\") nao diz que nada foi debitado")
    func expiredRefusalText() {
        let expired = SolanaEngineMessages.text(SolanaBroadcastError.preflightFailed("Transaction simulation failed: Blockhash not found"))
        #expect(expired == NetworkFailureText.expiredUnsure)
        #expect(!expired.contains("Nada foi debitado") && expired.contains("Confira a Atividade antes de enviar de novo"))
        #expect(NetworkFailureText.text(BroadcastRejection.expired) == NetworkFailureText.expiredUnsure)
        // A recusa por outro motivo segue como era.
        #expect(SolanaEngineMessages.text(SolanaBroadcastError.preflightFailed("custom program error: 0x1")).contains("Nada foi debitado"))
    }

    @Test("Acompanhamento pelo prazo do blockhash: pendente reenvia, vencido falha, historico confirma")
    func status() async throws {
        let (engine, network, _) = try await engine()
        let deadline = try F.lastValidBlockHeight()
        let recorded = try F.statuses()

        // Nao visto e dentro do prazo: pendente, e os mesmos bytes saem de novo.
        let first = try await signedSend(engine, network: network)
        let pendingID = try await engine.broadcast([first], chain: .solana)
        await network.setHeight(deadline - 10)
        #expect(await engine.status(pendingID, chain: .solana) == .pending)
        #expect(await network.sent == [first, first])

        // Regressao M4: passou do prazo so na altura confirmada, ou na finalizada de uma
        // fonte so, ou sem a folga: continua pendente.
        await network.setHeight(deadline + 1)
        await network.setFinalized([deadline + 1, deadline + 1])
        #expect(await engine.status(pendingID, chain: .solana) == .pending)
        await network.setFinalized([deadline + 500, deadline + 10])
        #expect(await engine.status(pendingID, chain: .solana) == .pending)
        // Pentest final, A1: o prazo guardado passou com folga nas duas fontes e nenhum historico conhece, mas o blockhash
        // dos bytes ainda vale para um dono (o prazo do plano veio encurtado por quem o entregou): pendente, nunca "venceu".
        await network.setFinalized([deadline + 500, deadline + 400])
        await network.setBlockhashValid([false, true, false])
        #expect(await engine.status(pendingID, chain: .solana) == .pending)
        await network.setBlockhashValid([true, true, true])
        #expect(await engine.status(pendingID, chain: .solana) == .pending)
        // Um dono so respondendo sobre o blockhash nao prova nada.
        await network.setBlockhashValid([false])
        #expect(await engine.status(pendingID, chain: .solana) == .pending)
        // O blockhash perguntado e o dos bytes assinados.
        let wire = try SolanaWireTransaction(bytes: first.raw)
        #expect(await network.blockhashQueries.last == wire.message.recentBlockhash)
        // Passou do prazo com folga nas duas fontes, o blockhash nao vale mais em nenhum dono e nenhum
        // historico conhece: venceu, nada foi debitado.
        await network.setBlockhashValid([false, false, false])
        guard case .failed(let expired) = await engine.status(pendingID, chain: .solana) else { Issue.record("deveria vencer"); return }
        #expect(expired.hasPrefix("A transação venceu"))

        // So o historico de um provedor conhece a transacao: nao venceu, e tambem nao esta confirmada (pentest final,
        // A3): vista por um, pendente ate o segundo dizer.
        let known = try await signedSend(engine, network: network)
        let knownID = try await engine.broadcast([known], chain: .solana)
        await network.setSecondHistory(knownID, try #require(recorded.first))
        #expect(await engine.status(knownID, chain: .solana) == .pending)
        #expect(await engine.lookup(unsure(knownID), chain: .solana) == .seen)

        // Um dos dois sorteados diz "finalizada" e o outro nao conhece, e o historico de todos tambem nao fecha em dois:
        // pendente. Um provedor so nao encerra o acompanhamento.
        let single = try await signedSend(engine, network: network)
        let singleID = try await engine.broadcast([single], chain: .solana)
        await network.setStatus(singleID, recent: recorded[0], history: nil)
        await network.setSecondRecent(singleID, nil)
        await network.setSecondHistory(singleID, SolanaSignatureStatus(slot: 7, confirmationStatus: "processed", error: nil))
        #expect(await engine.status(singleID, chain: .solana) == .pending)
        // Um "confirmada" e o outro "finalizada": dois donos dizem que entrou, confirmada.
        await network.setSecondRecent(singleID, SolanaSignatureStatus(slot: 7, confirmationStatus: "confirmed", error: nil))
        #expect(await engine.status(singleID, chain: .solana) == .confirmed(detail: "Confirmada na rede Solana."))

        // Passou do prazo, mas o historico mostra que entrou: confirmada.
        let second = try await signedSend(engine, network: network)
        let landedID = try await engine.broadcast([second], chain: .solana)
        #expect(Set([pendingID, knownID, singleID, landedID]).count == 4, "envios iguais com o mesmo id")
        await network.setStatus(landedID, recent: nil, history: recorded[0])
        let landed = await engine.status(landedID, chain: .solana)
        #expect(landed == .confirmed(detail: "Finalizada na rede Solana."), "devolveu \(landed)")

        // Entrou e falhou: a taxa foi cobrada; o erro do no nao aparece.
        let third = try await signedSend(engine, network: network)
        let failedID = try await engine.broadcast([third], chain: .solana)
        await network.setStatus(failedID, recent: recorded[1], history: nil)
        let failed = await engine.status(failedID, chain: .solana)
        guard case .failed(let reason) = failed else { Issue.record("deveria falhar; devolveu \(failed)"); return }
        #expect(reason.hasPrefix("A transação entrou num bloco e falhou") && !reason.contains("InsufficientFundsForRent"))

        // Um provedor diz que falhou e o outro que entrou: pendente, nunca "falhou" de uma fonte
        // so (auditoria de 31/10/2026).
        let fourth = try await signedSend(engine, network: network)
        let disputedID = try await engine.broadcast([fourth], chain: .solana)
        // Cada envio e uma transacao propria: com o mesmo id, o estado gravado de um passo vazava para o seguinte (11/12/2026,
        // no Android, com a assinatura deterministica: "confirmada" e "falhou" saiam pendentes).
        #expect(Set([pendingID, knownID, singleID, landedID, failedID, disputedID]).count == 6)
        await network.setStatus(disputedID, recent: recorded[1], history: nil)
        await network.setSecondHistory(disputedID, recorded[0])
        #expect(await engine.status(disputedID, chain: .solana) == .pending)
    }

    func unsure(_ id: String) -> UnsureSend {
        UnsureSend(wallet: wallet, chainID: Chain.solana.id, address: F.toly.base58, hash: id, sentAt: .now, asset: F.sol,
                   amount: 10_000_000, recipient: F.exchange.base58)
    }

    @Test("Acompanhamento sem leitura ou sem prazo conhecido nunca declara vencimento")
    func statusWithoutCertainty() async throws {
        let (engine, network, _) = try await engine()
        let signed = try await signedSend(engine, network: network)
        let id = try await engine.broadcast([signed], chain: .solana)
        await network.setHeight(UInt64.max)
        await network.setStatusFails(true)
        #expect(await engine.status(id, chain: .solana) == .pending)
        await network.setStatusFails(false)
        // Transacao de outra sessao: vai direto ao historico e, sem achar, fica pendente.
        let other = String(repeating: "1", count: 64)
        #expect(await engine.status(other, chain: .solana) == .pending)
        #expect(await network.statusQueries.last == true)
    }
}

/// `sendTransaction` recusado, como o no devolve.
private struct RPCErrorEnvelope: Decodable {
    let error: SolanaRPCError
}
