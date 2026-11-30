import EscaliburChains
import EscaliburCore

/// As contas de uma carteira fria no app: so chaves publicas e enderecos, lidos do aparelho, para mostrar saldo e
/// receber. Nada daqui assina: a conta sai com o caminho e a chave publica iguais aos da carteira quente da mesma
/// frase, e a chave privada nunca sai do aparelho.
public struct ColdAccounts: Sendable, Equatable {
    public let accounts: [DerivedAccount]
    /// A impressao BIP-32 da raiz (4 bytes), como o aparelho informa: so para reconhecer a mesma carteira.
    public let rootFingerprint: [UInt8]?
    /// As redes que o aparelho nao respondeu por este canal (o firmware ainda nao manda a rede pelo NFC, ou nao a tem).
    /// Ficam de fora da carteira, e a tela diz quais.
    public let missing: [String]
    /// A versao da Escalibur Cold que o aparelho informou no mesmo toque (`Features.escalibur_version`, "0.1.0"), para os
    /// ajustes da fria. `nil` com `firmwareBase` preenchido: firmware anterior ao campo (antes de 25/11/2026), e o app diz
    /// que e uma versao antiga. So o que o aparelho diz: a conferencia que vale e a da tela de instalacao.
    public var firmware: String?
    /// O numero da base que o aparelho informou (`major.minor.patch`, hoje 2.13.1). Nao e a versao da Escalibur: so diz
    /// que o aparelho respondeu a leitura da versao.
    public var firmwareBase: String?
    /// O quarto numero da versao (`Features.build_version`, 3 na 2.13.1.3), lido no mesmo toque. nil: nao informado.
    public var firmwareBuild: UInt32?
    /// A passphrase ligada no aparelho no toque em que as contas foram lidas (`Features.passphrase_protection`, que o
    /// aparelho so informa destravado). Com ela ligada, as contas sao as da carteira com passphrase (as chaves publicas que
    /// o aparelho guardou ao liga-la), e o pedido de assinatura vai com a carteira 01. `nil`: o aparelho nao disse; o
    /// pedido vai com a 00, e se a passphrase estiver ligada o aparelho recusa antes de qualquer tela.
    public var passphrase: Bool?
    /// A versao do pedido em lote que o aparelho anunciou no mesmo toque (`Features.escalibur_batch`). nil: nao anunciou.
    public var batchVersion: UInt32?
    /// O lote do XRP e da Stellar que o aparelho anunciou (`Features.escalibur_batch_ledgers`, mascara). nil: nao anunciou.
    public var ledgerBatches: UInt32?

    public init(accounts: [DerivedAccount], rootFingerprint: [UInt8]?, missing: [String] = [], firmware: String? = nil,
                firmwareBase: String? = nil, passphrase: Bool? = nil) {
        self.accounts = accounts
        self.rootFingerprint = rootFingerprint
        self.missing = missing
        self.firmware = firmware
        self.firmwareBase = firmwareBase
        self.passphrase = passphrase
    }

    /// A carteira do pedido de assinatura destas contas.
    public var orderWallet: ColdOrder.Wallet { passphrase == true ? .passphrase : .standard }
}

extension ColdDevice {
    /// As redes que a carteira fria le: Bitcoin (BIP-84), todas as EVM (o mesmo endereco em todas), as que o firmware da
    /// base ja responde (Solana, Tron, XRP Ledger, Stellar e Cardano com derivacao Icarus) e as cinco que a Escalibur pos
    /// no firmware (NEAR, Aptos, Sui, TON e Polkadot, mensagens 20100 a 20145). Todas pelo NFC (NFC-FORMATO 7.2).
    public static var readableChains: [Chain] {
        [.bitcoin] + Chain.all.filter { $0.family == .evm } + utxoChains + otherChains
    }

    /// Litecoin e Dogecoin: chave estendida da conta, como o Bitcoin, lidas depois das obrigatorias.
    public static var utxoChains: [Chain] { [.litecoin, .dogecoin] }

    /// As redes alem de Bitcoin e EVM, na ordem em que sao lidas.
    public static var otherChains: [Chain] { [.solana, .tron, .xrpl, .stellar, .cardano, .near, .aptos, .sui, .ton, .polkadot] }

    /// As mensagens de chave publica e de endereco das redes Ed25519 da Escalibur (todas com o mesmo desenho).
    static func ed25519Messages(_ chain: Chain) -> (getKey: ColdMessageType, key: ColdMessageType, getAddress: ColdMessageType, address: ColdMessageType)? {
        switch chain.family {
        case .near: return (.nearGetPublicKey, .nearPublicKey, .nearGetAddress, .nearAddress)
        case .aptos: return (.aptosGetPublicKey, .aptosPublicKey, .aptosGetAddress, .aptosAddress)
        case .sui: return (.suiGetPublicKey, .suiPublicKey, .suiGetAddress, .suiAddress)
        case .ton: return (.tonGetPublicKey, .tonPublicKey, .tonGetAddress, .tonAddress)
        case .polkadot: return (.polkadotGetPublicKey, .polkadotPublicKey, .polkadotGetAddress, .polkadotAddress)
        default: return nil
        }
    }

    /// Le as chaves publicas das contas, sem mostrar nada na tela do aparelho (a licenca foi a conexao). Bitcoin e EVM sao
    /// obrigatorias; das outras, a que o aparelho nao responde por este canal (`Failure_UnexpectedMessage`) fica em
    /// `missing`, e qualquer outro erro para a leitura inteira.
    public func readAccounts(in session: ColdSession) async throws -> ColdAccounts {
        let bitcoin = try await accountPublicKey(.bitcoin, in: session)
        let evm = try await accountPublicKey(.ethereum, in: session)
        var accounts = try Self.accounts(bitcoin: bitcoin, evm: evm)
        var missing: [String] = []
        for chain in Self.utxoChains {
            do {
                accounts.append(try Self.utxoAccount(chain, key: try await accountPublicKey(chain, in: session)))
            } catch ColdError.device(let failure) where failure.isUnexpectedMessage {
                missing.append(chain.id)
            }
        }
        for chain in Self.otherChains {
            do {
                accounts.append(try await otherAccount(chain, in: session))
            } catch ColdError.device(let failure) where failure.isUnexpectedMessage
                        || (chain.family == .cardano && (failure.message ?? "").contains("Cardano derivation")) {
                // O aparelho nao responde a rede por este canal, ou a sessao foi aberta sem a mestra Icarus.
                missing.append(chain.id)
            }
        }
        return ColdAccounts(accounts: accounts, rootFingerprint: bitcoin.rootFingerprint.map { $0.bigEndianByteArray }, missing: missing)
    }

    /// As contas a partir das duas chaves estendidas do aparelho: Bitcoin em m/84'/0'/0' (recebimento 0/0) e EVM em
    /// m/44'/60'/0'/0 (o endereco 0). Mesmos caminhos de `DefaultPaths`, mesmas chaves que a carteira quente deriva.
    static func accounts(bitcoin: ColdPublicKey, evm: ColdPublicKey) throws -> [DerivedAccount] {
        let h = DerivationPath.hardened
        // A profundidade e o indice da propria chave conferem o caminho que o aparelho usou.
        guard bitcoin.depth == 3, bitcoin.childNumber == h(0) else { throw ColdError.protocolViolation("conta Bitcoin fora do caminho") }
        guard evm.depth == 4, evm.childNumber == 0 else { throw ColdError.protocolViolation("conta EVM fora do caminho") }

        var result: [DerivedAccount] = []
        let btcAccount = try ExtendedPublicKey(publicKey: bitcoin.publicKey, chainCode: bitcoin.chainCode)
        let btcKey = try btcAccount.derive([0, 0]).publicKey
        result.append(DerivedAccount(chainID: Chain.bitcoin.id, path: DefaultPaths.path(for: .bitcoin),
                                     address: try Address.from(publicKey: btcKey, chain: .bitcoin), publicKey: btcKey, accountXPub: btcAccount))

        let evmKey = try ExtendedPublicKey(publicKey: evm.publicKey, chainCode: evm.chainCode).child(0).publicKey
        for chain in Chain.all where chain.family == .evm {
            result.append(DerivedAccount(chainID: chain.id, path: DefaultPaths.path(for: chain),
                                         address: try Address.from(publicKey: evmKey, chain: chain), publicKey: evmKey, accountXPub: nil))
        }
        return result
    }

    /// A conta Litecoin ou Dogecoin a partir da chave estendida da conta (m/84'/2'/0' e m/44'/3'/0'): o endereco de
    /// recebimento 0/0 sai dela aqui, como na carteira quente, e a xpub fica na conta para os enderecos de troco.
    static func utxoAccount(_ chain: Chain, key: ColdPublicKey) throws -> DerivedAccount {
        guard ColdDevice.utxoCoin(chain) != nil, key.depth == 3, key.childNumber == DerivationPath.hardened(0) else {
            throw ColdError.protocolViolation("conta \(chain.name) fora do caminho")
        }
        let account = try ExtendedPublicKey(publicKey: key.publicKey, chainCode: key.chainCode)
        let receive = try account.derive([0, 0]).publicKey
        return DerivedAccount(chainID: chain.id, path: DefaultPaths.path(for: chain),
                              address: try Address.from(publicKey: receive, chain: chain), publicKey: receive, accountXPub: account)
    }

    /// A conta de uma das outras redes, pelo caminho padrao do app (`DefaultPaths`), conferida antes de entrar:
    /// - Solana: a chave Ed25519 do aparelho; o endereco sai dela, aqui, e tem de ser o que o aparelho diz.
    /// - Stellar: o endereco G do aparelho; a chave publica sai dele (o endereco e a chave com checksum).
    /// - Tron e XRP Ledger: o endereco e a chave publica secp256k1 comprimida do mesmo caminho (`public_key`, campo 3 de
    ///   `TronAddress` e `RippleAddress`, desde 25/11/2026). O endereco sai da chave, aqui, e tem de ser o que o aparelho
    ///   diz; so entao a conta guarda a chave e pode enviar pela fria (a assinatura do toque 2 e conferida contra ela). O
    ///   firmware anterior, sem o campo: a conta fica so com o endereco, para saldo e receber, e o envio diz que falta.
    /// - Cardano: as chaves de pagamento (0/0) e de stake (2/0) da conta, derivacao Icarus; o endereco base sai das duas,
    ///   como na carteira quente.
    func otherAccount(_ chain: Chain, in session: ColdSession) async throws -> DerivedAccount {
        let path = DefaultPaths.path(for: chain)
        let p = path.components
        switch chain.family {
        case .solana, .near, .aptos, .sui, .ton, .polkadot:
            // A chave Ed25519 do aparelho; o endereco sai dela aqui, como na carteira quente, e tem de ser o que o
            // aparelho diz (TON: carteira v4r2, a do app).
            let m = Self.ed25519Messages(chain) ?? (.solanaGetPublicKey, .solanaPublicKey, .solanaGetAddress, .solanaAddress)
            let key = try await single(m.getKey, path: p, expecting: m.key, session: session) { try $0.required(1, $0.bytes) }
            let address = try await single(m.getAddress, path: p, expecting: m.address, session: session) { try $0.required(1, $0.string) }
            guard key.count == 32 else { throw ColdError.protocolViolation("chave \(chain.name) malformada") }
            let derived = try Address.from(publicKey: key, chain: chain)
            guard Self.sameAddress(derived, address, chain: chain) else {
                throw ColdError.protocolViolation("chave \(chain.name) nao bate com o endereco")
            }
            return DerivedAccount(chainID: chain.id, path: path, address: derived, publicKey: key, accountXPub: nil)
        case .stellar:
            let address = try await single(.stellarGetAddress, path: p, expecting: .stellarAddress, session: session) { try $0.required(1, $0.string) }
            guard let key = StellarKey.publicKey(of: address), try Address.from(publicKey: key, chain: chain) == address else {
                throw ColdError.protocolViolation("endereco Stellar malformado")
            }
            return DerivedAccount(chainID: chain.id, path: path, address: address, publicKey: key, accountXPub: nil)
        case .tron, .xrpl:
            let tron = chain.family == .tron
            let (address, key) = try await single(tron ? .tronGetAddress : .rippleGetAddress, path: p,
                                                  expecting: tron ? .tronAddress : .rippleAddress, session: session) {
                (try $0.required(1, $0.string), try $0.bytes(3))
            }
            guard case .success(let valid) = Address.validate(address, for: chain), valid.address == address else {
                throw ColdError.protocolViolation("endereco \(chain.name) malformado")
            }
            return DerivedAccount(chainID: chain.id, path: path, address: address, publicKey: try Self.secp256k1Key(key, address: address, chain: chain),
                                  accountXPub: nil)
        case .cardano:
            let account = Array(p.prefix(3))
            let payment = try await cardanoKey(account + [0, 0], session: session)
            let stake = try await cardanoKey(account + [2, 0], session: session)
            let address = try Address.from(publicKey: payment + stake, chain: chain)
            return DerivedAccount(chainID: chain.id, path: path, address: address, publicKey: payment, accountXPub: nil)
        default:
            throw ColdError.unsupportedChain(chain.id)
        }
    }

    /// A chave publica de Tron ou XRP que o aparelho mandou junto do endereco, conferida: 33 bytes, um ponto comprimido da
    /// curva na forma canonica, e o endereco que sai dela e o do aparelho. Sem a chave (firmware de antes do campo), vazia:
    /// a conta so recebe. Chave que nao bate com o endereco e recusa da leitura inteira, nunca "so o endereco".
    static func secp256k1Key(_ key: [UInt8]?, address: String, chain: Chain) throws -> [UInt8] {
        guard let key else { return [] }
        guard key.count == 33, key[0] == 0x02 || key[0] == 0x03,
              (try? Secp256k1.reformat(publicKey: key, compressed: true)) == key,
              (try? Address.from(publicKey: key, chain: chain)) == address
        else { throw ColdError.protocolViolation("chave \(chain.name) nao bate com o endereco") }
        return key
    }

    /// O mesmo endereco, na forma que cada rede compara: hex sem diferenca de caixa (Sui, Aptos); TON pela conta (o app e o
    /// aparelho podem escrever o mesmo endereco em formas diferentes, com e sem o bit de "bounceable").
    static func sameAddress(_ app: String, _ device: String, chain: Chain) -> Bool {
        if app == device { return true }
        switch chain.family {
        case .sui, .aptos: return app.lowercased() == device.lowercased()
        case .ton:
            guard case .success(let a) = TONAddress.parse(app), case .success(let b) = TONAddress.parse(device),
                  !a.testnet, !b.testnet else { return false }
            return a.address == b.address
        default: return false
        }
    }

    /// A chave publica Ed25519 (32 bytes) de um caminho Cardano, sem tela. Nunca vem chave privada.
    private func cardanoKey(_ path: [UInt32], session: ColdSession) async throws -> [UInt8] {
        try await exclusive {
            guard phase == .ready else { throw ColdError.notConnected }
            let reply = try await call(session: session.id, ColdRequests.cardanoGetPublicKey(path: path, show: false), expecting: .cardanoPublicKey)
            let node = try ProtoReader(try reply.required(2, reply.bytes))
            guard try node.bytes(5) == nil else { throw ColdError.protocolViolation("chave privada na resposta") }
            let key = try node.required(6, node.bytes)
            guard key.count == 32 else { throw ColdError.protocolViolation("chave Cardano malformada") }
            return key
        }
    }

    /// Um pedido de caminho, sem tela, e um campo da resposta.
    private func single<T: Sendable>(_ type: ColdMessageType, path: [UInt32], expecting: ColdMessageType, session: ColdSession,
                                     _ read: (ProtoReader) throws -> T) async throws -> T {
        try await exclusive {
            guard phase == .ready else { throw ColdError.notConnected }
            return try read(try await call(session: session.id, ColdRequests.pathAndShow(type, path: path, show: false), expecting: expecting))
        }
    }
}
