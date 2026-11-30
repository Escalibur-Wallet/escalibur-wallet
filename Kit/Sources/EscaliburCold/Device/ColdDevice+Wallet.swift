import EscaliburChains
import EscaliburCore

/// As chamadas de alto nivel: identidade do aparelho, enderecos e chaves publicas. Os caminhos sao os mesmos
/// da carteira quente (`DefaultPaths` de EscaliburChains): a mesma frase da o mesmo endereco no app e no
/// aparelho.
///
/// Assinatura (proximo lote): cada rede vira uma conversa propria sobre `call` (Bitcoin: SignTx e a troca
/// TxRequest/TxAck; EVM: EthereumSignTxEIP1559 e EthereumTxRequest/EthereumTxAck; Cardano com derivacao ICARUS
/// sempre), recebendo o plano ja validado por EscaliburChains e devolvendo so a assinatura.
extension ColdDevice {
    /// `Features` pela sessao sem carteira (0): modelo, versao, rotulo, se ha carteira e se esta desbloqueado.
    public func features() async throws -> ColdFeatures {
        try await exclusive {
            guard phase == .ready else { throw ColdError.notConnected }
            return try ColdFeatures(try await call(session: 0, ColdRequests.getFeatures, expecting: .features))
        }
    }

    /// O endereco de recebimento de `account` em `chain`, derivado no aparelho. Com `showOnDevice`, o aparelho
    /// mostra o endereco e so responde depois de o usuario confirmar na tela: e assim que se confere que o
    /// endereco do app e o da carteira fria.
    public func address(_ chain: Chain, account: UInt32 = 0, showOnDevice: Bool, in session: ColdSession) async throws -> String {
        try await exclusive {
            guard phase == .ready else { throw ColdError.notConnected }
            let path = DefaultPaths.path(for: chain, account: account).components
            switch chain.family {
            case .utxo:
                guard let coin = Self.utxoCoin(chain) else { throw ColdError.unsupportedChain(chain.id) }
                let reply = try await call(session: session.id,
                                           ColdRequests.getAddress(path: path, coinName: coin.name, show: showOnDevice, scriptType: coin.script),
                                           expecting: .address)
                return try reply.required(1, reply.string)
            case .evm:
                let reply = try await call(session: session.id, ColdRequests.ethereumGetAddress(path: path, show: showOnDevice),
                                           expecting: .ethereumAddress)
                return try reply.required(2, reply.string)
            case .solana, .tron, .xrpl, .stellar:
                let types: (ColdMessageType, ColdMessageType) = switch chain.family {
                case .solana: (.solanaGetAddress, .solanaAddress)
                case .tron: (.tronGetAddress, .tronAddress)
                case .xrpl: (.rippleGetAddress, .rippleAddress)
                default: (.stellarGetAddress, .stellarAddress)
                }
                guard account == 0 else { throw ColdError.unsupportedChain("\(chain.id) conta \(account)") }
                let reply = try await call(session: session.id, ColdRequests.pathAndShow(types.0, path: path, show: showOnDevice), expecting: types.1)
                return try reply.required(1, reply.string)
            default:
                throw ColdError.unsupportedChain(chain.id)
            }
        }
    }

    /// O nome da moeda no aparelho (`coin_name`) e o tipo de script do caminho do app (`DefaultPaths`): Bitcoin e Litecoin
    /// em BIP-84 (P2WPKH), Dogecoin em BIP-44 (P2PKH). As tres estao na lista de moedas do firmware da Escalibur
    /// (`coininfo.py.mako`: so BTC, LTC e DOGE) e respondem pelo NFC (NFC-FORMATO 7.2).
    static func utxoCoin(_ chain: Chain) -> (name: String, script: ColdScriptType)? {
        switch chain.id {
        case Chain.bitcoin.id: return ("Bitcoin", .p2wpkh)
        case Chain.litecoin.id: return ("Litecoin", .p2wpkh)
        case Chain.dogecoin.id: return ("Dogecoin", .p2pkh)
        default: return nil
        }
    }

    /// A chave publica estendida da conta: Bitcoin e Litecoin BIP-84 (m/84'/0'/conta', m/84'/2'/conta'), Dogecoin BIP-44
    /// (m/44'/3'/conta'), ou EVM
    /// (m/44'/60'/0'/0, o pai dos enderecos m/44'/60'/0'/0/i). Serve para o app derivar enderecos sozinho
    /// (so leitura) e conferir com o aparelho.
    public func accountPublicKey(_ chain: Chain, account: UInt32 = 0, showOnDevice: Bool = false, in session: ColdSession) async throws -> ColdPublicKey {
        try await exclusive {
            guard phase == .ready else { throw ColdError.notConnected }
            let h = DerivationPath.hardened
            switch chain.family {
            case .utxo:
                guard let coin = Self.utxoCoin(chain) else { throw ColdError.unsupportedChain(chain.id) }
                let path = Array(DefaultPaths.path(for: chain, account: account).components.prefix(3))
                guard path.count == 3, path[2] == h(account) else { throw ColdError.unsupportedChain(chain.id) }
                return try ColdPublicKey(try await call(
                    session: session.id,
                    ColdRequests.getPublicKey(path: path, coinName: coin.name, show: showOnDevice, scriptType: coin.script),
                    expecting: .publicKey))
            case .evm:
                guard account == 0 else { throw ColdError.unsupportedChain("\(chain.id) conta \(account)") }
                return try ColdPublicKey(try await call(
                    session: session.id, ColdRequests.ethereumGetPublicKey(path: [h(44), h(60), h(0), 0], show: showOnDevice),
                    expecting: .ethereumPublicKey))
            default:
                throw ColdError.unsupportedChain(chain.id)
            }
        }
    }
}
