import Foundation
import Testing
@testable import EscaliburChains
import EscaliburCore

/// A remocao da delegacao EIP-7702 (`EVMDelegationRevoke`).
///
/// De onde vem os vetores:
/// - hash da autorizacao: viem, `src/utils/authorization/hashAuthorization.test.ts` (tres vetores, com delegado e
///   chain_id quaisquer, inclusive o 0);
/// - codificacao do tipo 4: uma transacao real da Linea (bloco 32846909), lida por `eth_getTransactionByHash` em
///   08/12/2026. O keccak dos bytes remontados aqui tem de ser o hash que a rede deu a ela, e quem assinou a tupla e a
///   transacao sai da recuperacao das assinaturas;
/// - a remocao em si (conta para ela mesma, endereco zero, nonce + 1): uma remocao real da Ethereum (bloco 26588516),
///   com exatamente esta forma, que limpou o codigo da conta; e, para os bytes que a carteira assina com a chave de
///   teste, uma segunda implementacao, escrita a parte em Python puro (keccak, RLP, secp256k1 com RFC 6979), que
///   confere os vetores do viem e o hash de transacoes tipo 4 reais de dez redes.
@Suite("EVM: remover a delegacao EIP-7702")
struct EVMDelegationRevokeTests {
    typealias T = EVMTestSupport
    typealias Check = EVMDelegationRevokeCheck

    static let wallet = UUID()
    static let otherKey = "1111111111111111111111111111111111111111111111111111111111111111"
    static let delegate = T.address("0x63c0c19a282a1B52b07dD5a65b58948A07DAE32B")

    static func state(_ chain: Chain = .ethereum, nonces: [UInt64] = [7, 7], local: UInt64? = nil, pending: UInt64 = 0, gas: UInt64 = 46_382,
                      balance: BigUInt = BigUInt(decimal: "1000000000000000000")!, l1: BigUInt? = nil) -> EVMNetworkState {
        EVMNetworkState(chain: chain, pendingNonces: nonces, localNextNonce: local, localPendingCount: pending, baseFeePerGas: BigUInt(70_000_000),
                        priorityFees: EVMPriorityFees(slow: BigUInt(10_000_000), normal: BigUInt(50_000_000), fast: BigUInt(2_000_000_000)),
                        gasEstimate: gas, l1DataFee: l1, nativeBalance: balance, destinationHasCode: true)
    }

    static func plan(_ chain: Chain = .ethereum, delegate: EVMAddress? = delegate, state: EVMNetworkState? = nil, mined: UInt64 = 7,
                     estimated: Bool = true) throws -> SigningPlan {
        try EVMPlanner.planDelegationRevoke(walletID: wallet, account: try T.account(T.testKey), chain: chain, delegate: delegate,
                                            state: state ?? Self.state(chain), minedNonce: mined, gasEstimated: estimated)
    }

    /// O laco do assinador (`Signer.sign`): etapa por etapa, o pedido lido so depois de a anterior montar.
    static func sign(_ plan: SigningPlan, key: String = T.testKey) throws -> [SignedTransaction] {
        var out = [SignedTransaction]()
        for transaction in plan.transactions {
            out.append(try transaction.assemble(with: try transaction.signingRequests.map { try T.sign($0.payload, key: key) }))
        }
        return out
    }

    static func signature(_ payload: [UInt8], key: String) throws -> EVMSetCodeSignature {
        let produced = try T.sign(Hash.keccak256(payload), key: key)
        return EVMSetCodeSignature(yParity: produced.recoveryID!, r: BigUInt(bigEndian: Array(produced.bytes.prefix(32))),
                                   s: BigUInt(bigEndian: Array(produced.bytes.suffix(32))))
    }

    /// Uma transacao tipo 4 qualquer, assinada pela chave de teste: a remocao certa, mexida por `change`.
    static func raw(authKey: String = T.testKey, _ change: (inout EVMSetCodeFields) -> Void = { _ in }) throws -> [UInt8] {
        let account = try T.account(T.testKey)
        var fields = EVMSetCodeFields(
            chainID: 1, nonce: 7, maxPriorityFeePerGas: BigUInt(50_000_000), maxFeePerGas: BigUInt(190_000_000), gasLimit: 55_659,
            to: account.address.bytes, value: 0, data: [], accessList: [],
            authorizations: [.init(chainID: 1, address: EVMAddress.zero.bytes, nonce: 8, signature: .init(yParity: 0, r: 1, s: 1))]
        )
        change(&fields)
        for index in fields.authorizations.indices {
            let item = fields.authorizations[index]
            fields.authorizations[index].signature = try signature(
                EVMSetCodeFields.authorizationPayload(chainID: item.chainID, address: item.address, nonce: item.nonce), key: authKey)
        }
        return fields.signed(try signature(fields.signingPayload, key: T.testKey))
    }

    static func refusal(_ raw: [UInt8]) throws -> Check.Mismatch? {
        do {
            _ = try Check.signed(raw, chain: .ethereum, account: try T.account(T.testKey))
            return nil
        } catch let mismatch as Check.Mismatch {
            return mismatch
        }
    }

    // MARK: Vetores

    @Test("Hash da autorizacao: os tres vetores do viem")
    func authorizationHashVectors() {
        let delegate = T.bytes("be95c3f554e9fc85ec51be69a3d807a0d55bcf2c")
        let wagmi = T.bytes("fba3912ca04dd458c843e2ee08967fc04f3579c2")
        func hash(_ chain: UInt64, _ address: [UInt8], _ nonce: UInt64) -> String {
            Hex.encode(Hash.keccak256(EVMSetCodeFields.authorizationPayload(chainID: BigUInt(chain), address: address, nonce: BigUInt(nonce))))
        }
        #expect(hash(1, delegate, 40) == "5919da563810a99caf657d42bd10905adbd28b3b89b8a4577efa471e5e4b3914")
        #expect(hash(69, wagmi, 420) == "9aeacccc1b8571dfc4fb4ba734dbde6e94d6c0188484413585144a755c359aac")
        #expect(hash(0, delegate, 0) == "70f22b957bc18cbaa757a12cc3e5fa5268b98b24afe15a35a76e6874748a8bfa")
    }

    @Test("Codificacao do tipo 4: uma transacao real da Linea da o hash que a rede deu")
    func realTransactionHash() throws {
        let tuple = EVMSetCodeFields.Authorization(
            chainID: BigUInt(0xe708), address: T.bytes("892afd59e2523e91b8a9cdc56a928c4c7d4a9db9"), nonce: BigUInt(0x8d),
            signature: .init(yParity: 1, r: T.big("60cc2e8d9fab1c8f6902e89438bf76e61bd9d7f5f7dc0e170d9e8de1edf7408d"),
                             s: T.big("2356ebd1cef074765b042203a22386ad5832319fb068f53e26a0c16a15fe93c8"))
        )
        let fields = EVMSetCodeFields(
            chainID: BigUInt(0xe708), nonce: BigUInt(0x9fa), maxPriorityFeePerGas: BigUInt(0x68e7780), maxFeePerGas: BigUInt(0x2756cd00),
            gasLimit: BigUInt(0x493e0), to: T.bytes("036e0865f170e5cfbbca7b8d13ab0d6ddc45f475"), value: 0,
            data: T.bytes("eed2849a0000000000000000000000000000000000000000000000000000000000000040000000000000000000000000c603ff55fadcdbbebc19cc48b271b9b90ca090680000000000000000000000000000000000000000000000000000000000000000"),
            accessList: [], authorizations: [tuple]
        )
        let r = T.big("c529f5ae267f41ddd4de86315f6deb2bf962fcad2f1bf94b560be589b84e2df1")
        let s = T.big("612892b35ee722c8f9c49076dc5bf02796f648de8bf29d2951a0ef1dd814ea57")
        let raw = fields.signed(.init(yParity: 1, r: r, s: s))
        #expect(Hex.encode(Hash.keccak256(raw)) == "b6addba9357a34c193c0a270e6cbd4029a6f443b9f8d93480022fce2ca6af61d")
        // Quem assinou a transacao e o `from` que a rede mostra: o que se assina e keccak(0x04 || rlp dos dez campos).
        let key = try Secp256k1.recover(digest: Hash.keccak256(fields.signingPayload), compact: r.bigEndianBytes(padTo: 32)! + s.bigEndianBytes(padTo: 32)!,
                                        recoveryID: 1, compressed: true)
        #expect(try EVMAddress(publicKey: key) == T.address("0xd52573f6d4f68d8e7f8fe2ed50a1023c5f6fe82a"))
        // A leitura estrita rele os mesmos bytes.
        #expect(try StrictRLP.decode(Array(raw.dropFirst())).encoded == Array(raw.dropFirst()))
    }

    @Test("Uma remocao real da Ethereum (bloco 26588516) passa pelo conferidor, e a rede limpou o codigo com ela")
    func realRevocation() throws {
        // Transacao 0xdbc18f43...cb04, lida por `eth_getTransactionByHash` em 08/12/2026: recibo com status 1 e 36800 de
        // gas (46000 menos o reembolso), `eth_getCode` da conta com 0xef0100... no bloco anterior e vazio no bloco dela.
        // Tem exatamente a forma que a carteira monta: para a propria conta, sem valor nem dados, uma tupla para o
        // endereco zero com o chain_id da rede e o nonce da transacao (6) mais um (7).
        let raw = T.bytes("04f8c60106821a80840d24703c82b52e94830f466d594d367a55bb881e921c747d24fe3d408080c0f85cf85a019400000000000000000000000000000000000000000780a0edddf13a82eeef73a89464d3b6bee2a94d71b17f4286352c7aaf113b38532a5ea01f30b3c7a56eec7be51ca69207b1b752e871ffe03a730b4e401d5013517c784901a048f07420dfe337d9b4463a7813e6ccf7bf63b335164bfc4016558a0308544eafa0223761dcacffdb02ace15d44a298c1f56b9bd7ead0e0672dc5d7cad58865752a")
        #expect(Hex.encode(Hash.keccak256(raw)) == "dbc18f435c86a95376fbcaa0714a75da64f0e48f461b20c26ce9d4444bc2cb04")
        let account = try EVMAccount(path: DerivationPath("m/44'/60'/0'/0/0")!,
                                     publicKey: T.bytes("02f7bac884de664b866274befeb14a282c05105f95d91d845c527a870b3901921c"))
        #expect(account.address == T.address("0x830f466d594d367a55bb881e921c747d24fe3d40"))
        let decoded = try Check.signed(raw, chain: .ethereum, account: account)
        #expect(decoded.nonce == 6 && decoded.gasLimit == 46_382 && decoded.chainID == 1)
        // A mesma transacao, remontada pelos campos da carteira, da os mesmos bytes.
        let revoke = try EVMDelegationRevoke(chain: .ethereum, account: account, nonce: 6, maxPriorityFeePerGas: BigUInt(6784),
                                             maxFeePerGas: BigUInt(220_491_836), gasLimit: 46_382)
        let fields = revoke.fields(.init(yParity: 0, r: T.big("edddf13a82eeef73a89464d3b6bee2a94d71b17f4286352c7aaf113b38532a5e"),
                                         s: T.big("1f30b3c7a56eec7be51ca69207b1b752e871ffe03a730b4e401d5013517c7849")))
        #expect(fields.signed(.init(yParity: 1, r: T.big("48f07420dfe337d9b4463a7813e6ccf7bf63b335164bfc4016558a0308544eaf"),
                                    s: T.big("223761dcacffdb02ace15d44a298c1f56b9bd7ead0e0672dc5d7cad58865752a"))) == raw)
    }

    @Test("A remocao, byte a byte, igual a segunda implementacao (Python)")
    func revokeMatchesReference() throws {
        let account = try T.account(T.testKey)
        #expect(Hex.encode(account.address.bytes) == "9d8a62f656a8d1615c1294fd71e9cfb3e4855a4f")
        let revoke = try EVMDelegationRevoke(chain: .ethereum, account: account, nonce: 7, maxPriorityFeePerGas: BigUInt(1_500_000_000),
                                             maxFeePerGas: BigUInt(30_000_000_000), gasLimit: 55_200)
        #expect(revoke.authorizationNonce == 8)
        #expect(Hex.encode(Hash.keccak256(try revoke.authorizationPayload())) == "4129d3b26caf29aba8e09d7309f00d2c332cd5436a0bbc546f1f06c42a22fb1c")
        let slot = EVMRevokeSlot()
        let first = EVMRevokeAuthorizationStep(revoke: revoke, slot: slot)
        let second = EVMRevokeTransactionStep(revoke: revoke, slot: slot)
        // Antes da etapa 1, a etapa 2 nao tem o que assinar, e montar falha.
        #expect(second.signingRequests.isEmpty)
        #expect(throws: SigningError.wrongSignatureCount) { _ = try second.assemble(with: []) }
        _ = try first.assemble(with: try first.signingRequests.map { try T.sign($0.payload, key: T.testKey) })
        let signed = try second.assemble(with: try second.signingRequests.map { try T.sign($0.payload, key: T.testKey) })
        #expect(Hex.encode(signed.raw) == "04f8c901078459682f008506fc23ac0082d7a0949d8a62f656a8d1615c1294fd71e9cfb3e4855a4f8080c0f85cf85a019400000000000000000000000000000000000000000801a0349732cebe1c77a84c0427b86142a4e502ee032d56cf818f1ab668baf6bdf807a059ae102820c099f5b273604807413f93160e1a520820bf33b4f5e8eed8d07e3c01a0f0d4441c7641a2ffadd0cb8444c13c4c31399a1dfcb4c01e47541d638ec5168ca06d65518e387678f68551ce30f8454e1d371dbc8766a54081452955d767a6f1e5")
        #expect(signed.id == "0x7dcaee44725870ba1b7041e0f20fa9a75dd09ae502ddc85789dd24eed3ac35fb")

        // Base, nonce 0, gorjeta 0: os inteiros zero saem como string vazia.
        let base = try EVMDelegationRevoke(chain: .base, account: account, nonce: 0, maxPriorityFeePerGas: 0, maxFeePerGas: BigUInt(12_345_678), gasLimit: 46_000)
        let baseSlot = EVMRevokeSlot()
        _ = try EVMRevokeAuthorizationStep(revoke: base, slot: baseSlot).assemble(with: [try T.sign(Hash.keccak256(try base.authorizationPayload()), key: T.testKey)])
        let step = EVMRevokeTransactionStep(revoke: base, slot: baseSlot)
        let baseSigned = try step.assemble(with: try step.signingRequests.map { try T.sign($0.payload, key: T.testKey) })
        #expect(Hex.encode(baseSigned.raw) == "04f8c7822105808083bc614e82b3b0949d8a62f656a8d1615c1294fd71e9cfb3e4855a4f8080c0f85ef85c8221059400000000000000000000000000000000000000000101a0d71f1354b730f691be78489abcedd9c00877c1a55c62dcef68ea90ffae47a4f8a04b129256d5862d8e3adca94f805d753cbd936c748a6127c886f0a8f901256a5f80a01eb98a99705529a8fa391e43e52fcdeefbf184254a9895585214645a43666a37a040d44a7ab06526f7ef45acc601ca8be2eee8688f9051f15ece0af70717ec142e")
    }

    // MARK: A funcao de autorizacao

    @Test("A autorizacao so assina o endereco zero, nunca com chain_id 0, e so nas redes com tipo 4")
    func authorizationGate() throws {
        #expect(throws: EVMDelegationRevokeError.authorizationNotZeroAddress) {
            _ = try EVMRevokeAuthorization.signingPayload(chain: .ethereum, address: Self.delegate, nonce: 8)
        }
        var almostZero = [UInt8](repeating: 0, count: 20)
        almostZero[19] = 1
        #expect(throws: EVMDelegationRevokeError.authorizationNotZeroAddress) {
            _ = try EVMRevokeAuthorization.signingPayload(chainID: 1, address: almostZero, nonce: 8)
        }
        #expect(throws: EVMDelegationRevokeError.authorizationNotZeroAddress) {
            _ = try EVMRevokeAuthorization.signingPayload(chainID: 1, address: [UInt8](repeating: 0, count: 19), nonce: 8)
        }
        #expect(throws: EVMDelegationRevokeError.authorizationChainIDZero) {
            _ = try EVMRevokeAuthorization.signingPayload(chainID: 0, address: EVMAddress.zero.bytes, nonce: 8)
        }
        #expect(throws: EVMDelegationRevokeError.nonceOutOfRange) {
            _ = try EVMRevokeAuthorization.signingPayload(chainID: 1, address: EVMAddress.zero.bytes, nonce: .max)
        }
        #expect(throws: EVMDelegationRevokeError.networkWithoutSetCode) {
            _ = try EVMRevokeAuthorization.signingPayload(chain: .avalanche, address: .zero, nonce: 8)
        }
        #expect(throws: EVMDelegationRevokeError.notEVMChain) {
            _ = try EVMRevokeAuthorization.signingPayload(chain: .tron, address: .zero, nonce: 8)
        }
        let payload = try EVMRevokeAuthorization.signingPayload(chain: .ethereum, address: .zero, nonce: 8)
        #expect(Hex.encode(payload) == "05d70194" + String(repeating: "00", count: 20) + "08")
        #expect(!EVMRevokeAuthorization.supports(.avalanche))
        #expect(EVMRevokeAuthorization.supports(.ethereum) && EVMRevokeAuthorization.supports(.arbitrum) && EVMRevokeAuthorization.supports(.base))
    }

    @Test("A guarda de chamada continua recusando tipo 4")
    func guardStillRefuses() {
        #expect(throws: EVMCallRefusal.eip7702Authorization) {
            _ = try EVMCallGuard.inspect(EVMCallProposal(transactionType: 4, to: Self.delegate, value: 0, data: []), policy: EVMCallPolicy())
        }
    }

    // MARK: Plano

    @Test("O plano: conta para ela mesma, uma tupla para o zero, nonce + 1, s baixo, revisao com o contrato inteiro")
    func planShape() throws {
        let plan = try Self.plan()
        let account = try T.account(T.testKey)
        #expect(plan.review.kind == .removeDelegation)
        #expect(plan.review.title == EVMDelegationRevokeText.title)
        #expect(plan.review.lines.contains { $0.value == Self.delegate.checksummed && $0.verbatim })
        #expect(plan.review.lines.contains { $0.value == account.address.checksummed && $0.verbatim })
        #expect(plan.review.outgoing == nil && plan.review.recipient == nil)
        let decoded = try Check.plan(plan, chain: .ethereum, owner: account.address.checksummed)
        #expect(decoded.nonce == 7)
        // 46382 * 1,2.
        #expect(decoded.gasLimit == 55_659)
        #expect(decoded.maxFeePerGas == BigUInt(190_000_000) && decoded.maxPriorityFeePerGas == BigUInt(50_000_000))

        let signed = try Self.sign(plan)
        #expect(signed.count == 2)
        #expect(try Check.signed(signed[1].raw, chain: .ethereum, account: account) == decoded)
        guard case .list(let items) = try StrictRLP.decode(Array(signed[1].raw.dropFirst())), case .list(let list) = items[9],
              case .list(let tuple) = list[0] else { Issue.record("forma"); return }
        #expect(signed[1].raw[0] == 0x04 && items.count == 13 && list.count == 1 && tuple.count == 6)
        #expect(items[5] == .bytes(account.address.bytes))
        #expect(items[6] == .bytes([]) && items[7] == .bytes([]) && items[8] == .list([]))
        #expect(tuple[0] == .bytes([1]) && tuple[1] == .bytes([UInt8](repeating: 0, count: 20)) && tuple[2] == .bytes([8]))
        for s in [tuple[5], items[12]] {
            guard case .bytes(let bytes) = s else { Issue.record("s"); return }
            #expect(BigUInt(bigEndian: bytes) <= EVMSignature.halfOrder)
        }
        // A etapa 1 e a tupla, e nao uma transacao: nao comeca com tipo nenhum.
        #expect(signed[0].raw == RLP.list(tuple).encoded)
        // Outra chave nao assina este plano.
        #expect(throws: SigningError.malformedSignature) { _ = try Self.sign(try Self.plan(), key: Self.otherKey) }
        // Sem a estimativa dos operadores, a revisao diz que o gas veio da regra.
        let formula = try Self.plan(state: Self.state(gas: 46_000), estimated: false)
        #expect(formula.review.lines.contains { $0.label == "Gás" })
        #expect(try Check.plan(formula, chain: .ethereum, owner: account.address.checksummed).gasLimit == 55_200)
    }

    @Test("A tupla e valida sempre que a transacao e: mesma chave, mesmo chain_id, nonce da tupla = nonce da transacao + 1")
    func tupleValidWheneverTransactionIs() throws {
        let account = try T.account(T.testKey)
        for chain in [Chain.ethereum, .bnb, .base, .arbitrum] {
            let plan = try Self.plan(chain, state: Self.state(chain, l1: chain == .base ? BigUInt(1_000) : nil))
            let signed = try Self.sign(plan)
            guard case .list(let items) = try StrictRLP.decode(Array(signed[1].raw.dropFirst())), case .list(let list) = items[9],
                  case .list(let tuple) = list[0] else { Issue.record("forma"); return }
            let transactionChain = try Check.integer(items[0])
            let tupleNonce = try Check.integer(tuple[2])
            let transactionNonce = try Check.integer(items[1])
            // chain_id da tupla = chain_id da transacao = o da rede.
            #expect(tuple[0] == items[0] && transactionChain == BigUInt(chain.evmChainID!))
            // nonce da tupla = nonce da transacao + 1: o nonce da conta depois de a transacao incrementar.
            #expect(tupleNonce == transactionNonce + BigUInt(1))
            // A mesma chave assina as duas: a tupla recupera a conta, e a transacao tambem.
            let message = EVMSetCodeFields.authorizationPayload(chainID: try Check.integer(tuple[0]), address: EVMAddress.zero.bytes,
                                                                nonce: try Check.integer(tuple[2]))
            try Check.signature(Array(tuple.suffix(3)), over: message, by: account)
            try Check.signature(Array(items.suffix(3)), over: [0x04] + RLP.list(Array(items.prefix(10))).encoded, by: account)
        }
    }

    @Test("A tupla para a simulacao sai dos bytes assinados")
    func signedAuthorizationFromRaw() throws {
        let plan = try Self.plan()
        let signed = try Self.sign(plan)
        let tuple = try #require(Check.signedAuthorization(signed[1].raw))
        #expect(tuple["chainId"] == "0x1" && tuple["nonce"] == "0x8")
        #expect(tuple["address"] == Hex.encode(EVMAddress.zero.bytes, prefix: true))
        let step = try #require(plan.transactions[1] as? EVMRevokeTransactionStep)
        #expect(tuple == step.signedAuthorization)
        #expect(Check.signedAuthorization(Array(signed[1].raw.dropLast())) == nil)
    }

    @Test("Dois planos, cada um com a sua tupla: a assinatura de um nao vai para o outro")
    func slotsAreSeparate() throws {
        let first = try Self.plan(state: Self.state(nonces: [7, 7]), mined: 7)
        let second = try Self.plan(state: Self.state(nonces: [9, 9]), mined: 9)
        let a = try #require(first.transactions[1] as? EVMRevokeTransactionStep)
        let b = try #require(second.transactions[1] as? EVMRevokeTransactionStep)
        #expect(a.slot !== b.slot)
        _ = try Self.sign(first)
        #expect(a.signedAuthorization != nil && b.signedAuthorization == nil)
        #expect(b.signingRequests.isEmpty)
        let signedSecond = try Self.sign(second)
        #expect(Check.signedAuthorization(signedSecond[1].raw)?["nonce"] == "0xa")
        #expect(a.signedAuthorization?["nonce"] == "0x8")
    }

    @Test("O plano recusa conta sem delegacao, fila ocupada, fontes discordando, rede sem tipo 4 e saldo sem a taxa")
    func planRefusals() throws {
        #expect(throws: EVMDelegationRevokeError.accountNotDelegated) { _ = try Self.plan(delegate: nil) }
        // A fila deste aparelho tem transacao em transito.
        #expect(throws: EVMDelegationRevokeError.nonceQueueBusy) { _ = try Self.plan(state: Self.state(nonces: [8, 8], local: 8, pending: 1)) }
        // A rede tem transacao pendente da conta (outro aparelho): pendente acima do minerado.
        #expect(throws: EVMDelegationRevokeError.nonceQueueBusy) { _ = try Self.plan(state: Self.state(nonces: [8, 8]), mined: 7) }
        #expect(throws: EVMDelegationRevokeError.nonceSourcesDisagree) { _ = try Self.plan(state: Self.state(nonces: [7, 8])) }
        #expect(throws: EVMDelegationRevokeError.nonceSourcesDisagree) { _ = try Self.plan(state: Self.state(nonces: [7, 7]), mined: 9) }
        #expect(throws: EVMPlanError.nonceNeedsTwoSources) { _ = try Self.plan(state: Self.state(nonces: [7])) }
        #expect(throws: EVMDelegationRevokeError.networkWithoutSetCode) { _ = try Self.plan(.avalanche) }
        #expect(throws: EVMPlanError.chainMismatch) { _ = try Self.plan(.base, state: Self.state(.ethereum)) }
        // Estimativa de quem ignorou a autorizacao (21000).
        #expect(throws: EVMPlanError.invalidGasEstimate) { _ = try Self.plan(state: Self.state(gas: 21_000)) }
        #expect(throws: EVMPlanError.self) { _ = try Self.plan(state: Self.state(balance: 1_000)) }
    }

    // MARK: Conferencia dos bytes

    @Test("A conferencia aceita a remocao e recusa outra tupla, duas tuplas, dados, valor, outro destino e o resto")
    func checkRefusesOtherShapes() throws {
        #expect(try Self.refusal(try Self.raw()) == nil)
        #expect(try Self.refusal(try Self.raw { $0.authorizations[0].address = Self.delegate.bytes }) == .authorizationAddress)
        #expect(try Self.refusal(try Self.raw { $0.authorizations.append($0.authorizations[0]) }) == .authorizationCount)
        #expect(try Self.refusal(try Self.raw { $0.authorizations = [] }) == .authorizationCount)
        #expect(try Self.refusal(try Self.raw { $0.data = [0x00] }) == .hasData)
        #expect(try Self.refusal(try Self.raw { $0.value = 1 }) == .hasValue)
        #expect(try Self.refusal(try Self.raw { $0.to = Self.delegate.bytes }) == .wrongDestination)
        #expect(try Self.refusal(try Self.raw { $0.to = [] }) == .wrongDestination)
        #expect(try Self.refusal(try Self.raw { $0.accessList = [.list([.bytes(Self.delegate.bytes), .list([])])] }) == .hasAccessList)
        #expect(try Self.refusal(try Self.raw { $0.authorizations[0].chainID = 0 }) == .authorizationChain)
        #expect(try Self.refusal(try Self.raw { $0.authorizations[0].chainID = 8453 }) == .authorizationChain)
        #expect(try Self.refusal(try Self.raw { $0.chainID = 8453 }) == .wrongChain)
        // O nonce da autorizacao tem de ser o da transacao mais um: igual, a rede pularia a tupla.
        #expect(try Self.refusal(try Self.raw { $0.authorizations[0].nonce = 7 }) == .authorizationNonce)
        #expect(try Self.refusal(try Self.raw { $0.authorizations[0].nonce = 9 }) == .authorizationNonce)
        #expect(try Self.refusal(try Self.raw { $0.gasLimit = 45_999 }) == .gasOutOfBounds)
        #expect(try Self.refusal(try Self.raw { $0.gasLimit = 1_000_001 }) == .gasOutOfBounds)
        #expect(try Self.refusal(try Self.raw { $0.maxFeePerGas = BigUInt(501_000_000_000) }) == .feeOutOfBounds)
        #expect(try Self.refusal(try Self.raw { $0.maxPriorityFeePerGas = BigUInt(190_000_001) }) == .feeOutOfBounds)
        // A tupla assinada por outra chave: seria a remocao de outra conta.
        #expect(try Self.refusal(try Self.raw(authKey: Self.otherKey)) == .wrongSigner)
        // Outro tipo, lixo no fim, tamanho errado.
        var other = try Self.raw()
        other[0] = 0x02
        #expect(try Self.refusal(other) == .malformed)
        #expect(try Self.refusal(try Self.raw() + [0x00]) == .malformed)
        #expect(try Self.refusal([0x04]) == .malformed)
        // A conta errada: a remocao certa de outra conta.
        #expect(throws: Check.Mismatch.wrongDestination) {
            _ = try Check.signed(try Self.raw(), chain: .ethereum, account: try T.account(Self.otherKey))
        }
        #expect(throws: Check.Mismatch.wrongChain) { _ = try Check.signed(try Self.raw(), chain: .base, account: try T.account(T.testKey)) }
    }

    @Test("s alto e recusado, na tupla e na transacao")
    func highS() throws {
        let order = BigUInt(bigEndian: T.bytes("fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141"))
        guard case .list(var items) = try StrictRLP.decode(Array(try Self.raw().dropFirst())) else { Issue.record("forma"); return }
        func flipped(_ triple: [RLP]) -> [RLP] {
            guard case .bytes(let y) = triple[0], case .bytes(let s) = triple[2] else { return triple }
            return [.uint(y.isEmpty ? 1 : 0), triple[1], .uint(order - BigUInt(bigEndian: s))]
        }
        // Na transacao.
        var outer = items
        outer.replaceSubrange(10..<13, with: flipped(Array(items[10..<13])))
        #expect(try Self.refusal([0x04] + RLP.list(outer).encoded) == .highS)
        // Na tupla (a assinatura de fora deixa de valer, mas a tupla e conferida antes).
        guard case .list(let list) = items[9], case .list(let tuple) = list[0] else { Issue.record("tupla"); return }
        items[9] = .list([.list(Array(tuple.prefix(3)) + flipped(Array(tuple.suffix(3))))])
        #expect(try Self.refusal([0x04] + RLP.list(items).encoded) == .highS)
    }

    @Test("A mensagem da autorizacao e conferida pelos bytes")
    func authorizationMessageCheck() throws {
        let good = EVMSetCodeFields.authorizationPayload(chainID: 1, address: EVMAddress.zero.bytes, nonce: 8)
        try Check.authorization(good, chain: .ethereum, transactionNonce: 7)
        #expect(throws: Check.Mismatch.authorizationNonce) { try Check.authorization(good, chain: .ethereum, transactionNonce: 8) }
        #expect(throws: Check.Mismatch.authorizationChain) { try Check.authorization(good, chain: .base, transactionNonce: 7) }
        #expect(throws: Check.Mismatch.authorizationAddress) {
            try Check.authorization(EVMSetCodeFields.authorizationPayload(chainID: 1, address: Self.delegate.bytes, nonce: 8), chain: .ethereum, transactionNonce: 7)
        }
        #expect(throws: Check.Mismatch.authorizationChain) {
            try Check.authorization(EVMSetCodeFields.authorizationPayload(chainID: 0, address: EVMAddress.zero.bytes, nonce: 8), chain: .ethereum, transactionNonce: 7)
        }
        #expect(throws: Check.Mismatch.malformed) { try Check.authorization([0x04] + Array(good.dropFirst()), chain: .ethereum, transactionNonce: 7) }
        #expect(throws: Check.Mismatch.wrongChain) { try Check.authorization(good, chain: .avalanche, transactionNonce: 7) }
    }

    @Test("A conferencia do plano recusa plano de outra conta, de outra rede e de outro tipo")
    func planCheck() throws {
        let plan = try Self.plan()
        let account = try T.account(T.testKey)
        #expect(throws: Check.Mismatch.wrongAccount) { _ = try Check.plan(plan, chain: .ethereum, owner: Self.delegate.checksummed) }
        #expect(throws: Check.Mismatch.notRevokePlan) { _ = try Check.plan(plan, chain: .base, owner: account.address.checksummed) }
        let send = try EVMPlanner.planNativeSend(walletID: Self.wallet, account: account, chain: .ethereum, to: Self.delegate, amount: 1,
                                                 state: EVMPlannerTests.state())
        #expect(throws: Check.Mismatch.notRevokePlan) { _ = try Check.plan(send, chain: .ethereum, owner: account.address.checksummed) }
    }

    @Test("Leitura RLP estrita: recusa o que nao e canonico")
    func strictRLP() {
        // Byte unico com prefixo, tamanho longo sem precisar, zero a esquerda no tamanho, sobra, lista cortada.
        for bad in ["8100", "b801aa", "b90038" + String(repeating: "aa", count: 56), "c180aa", "c2", "f800", ""] {
            #expect(throws: StrictRLP.Malformed.self) { _ = try StrictRLP.decode(T.bytes(bad)) }
        }
        #expect((try? StrictRLP.decode(T.bytes("c3018080"))) == .list([.bytes([1]), .bytes([]), .bytes([])]))
    }
}
