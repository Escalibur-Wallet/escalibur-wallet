import EscaliburChains
import EscaliburCore
import Foundation

/// O contrato colado em qualquer busca de moeda (pedido do dono, 14/12/2026): a moeda aparece, sem rede nenhuma.
///
/// A busca procura nome e simbolo, e o contrato colado nao achava nada: `CoinCatalog.mayCarrySecret` o trata como um possivel
/// segredo e nada sai do aparelho (continua assim: um contrato nunca vai ao `/search`). Aqui ele e reconhecido so pelo que o app
/// ja tem, na ordem de confianca:
///
/// 1. a lista verificada (`TokenRegistry`): o ativo verificado, como ele aparece em qualquer tela. Um contrato da lista nunca
///    vira linha do catalogo nem de "nao verificada";
/// 2. as moedas custom da carteira;
/// 3. os tokens fora da lista que a carteira tem, sem suspeita (o suspeito tira a rede inteira da resposta, sem a linha de
///    buscar na rede: o `OtherTokens` tambem nao deixa adicionar um suspeito);
/// 4. os tokens fora da lista ja usados numa troca ou ordem;
/// 5. a lista do CoinGecko que vai dentro do app (`CoinList`), como moeda nao verificada, e nunca a que imita um simbolo ou nome
///    protegido nesta rede (`TokenSafety.imitates`).
///
/// Sem nada disso, e com o formato valido, uma linha so: buscar este contrato na rede, que abre o Adicionar moeda (a leitura nos
/// dois provedores, o aviso de nao verificado, o contrato inteiro e a leitura do contrato). A leitura so sai nesse toque:
/// perguntar por um contrato identifica o aparelho (o comentario de `MarketService.tokenImage`).
///
/// Antes de tudo, a porta do segredo: a frase, a chave privada e os 64 hexadecimais nao dao linha nenhuma. A rede vem so da
/// validacao da moeda custom em cada rede pedida (`CustomToken.kind`, com o checksum de cada uma), nunca de um palpite pelo
/// formato. Puro: sem rede, sem relogio, sem estado.
public enum ContractLookup {
    /// Uma rede em que o texto e um contrato valido, na forma canonica (EIP-55, mestre da TON bounceable), ou um emissor (XRP
    /// Ledger e Stellar, sem o codigo). `listed`: o token da lista verificada com este contrato nesta rede.
    public struct Candidate: Sendable, Hashable {
        public let chain: Chain
        /// `.token` com o contrato canonico, ou `.issued` com o codigo vazio (so o emissor).
        public let kind: Asset.Kind
        /// Os tokens da lista com este contrato (um so) ou com este emissor (um por codigo).
        public let listed: [Asset]

        public var isIssuer: Bool {
            if case .issued = kind { return true }
            return false
        }
    }

    /// Uma linha da resposta.
    public struct Match: Sendable, Hashable, Identifiable {
        public enum Source: String, Sendable, Hashable, Codable {
            /// Da lista verificada: o ativo verificado, como aparece em qualquer tela.
            case listed
            /// Moeda custom salva: vai direto onde a custom ja vai.
            case custom
            /// Token fora da lista que a carteira tem, sem suspeita.
            case held
            /// Token fora da lista ja usado numa troca ou ordem, que a carteira nao tem mais nem salvou.
            case traded
            /// Da lista do CoinGecko dentro do app: moeda nao verificada.
            case catalog
            /// Formato valido e nada no aparelho: a linha "Buscar este contrato na rede", que abre o Adicionar moeda.
            case unknown
        }

        public let source: Source
        /// O ativo da linha; nil em `.unknown`.
        public let asset: Asset?
        /// A rede da linha; em `.unknown`, as redes em que o formato vale (a mesma forma em varias EVM), na ordem das redes.
        public let chains: [Chain]
        /// O contrato canonico (ou o emissor).
        public let kind: Asset.Kind
        /// O id do CoinGecko: o da lista verificada, ou o que a lista de dentro do app confirma por este contrato nesta rede.
        public let coinID: String?
        /// A custom (ou a usada numa troca) imita um simbolo ou nome protegido: a linha leva o selo de suspeita.
        public let imitates: Bool

        public var id: String {
            if let asset { return "\(source.rawValue)|\(asset.id)" }
            return "\(source.rawValue)|" + chains.map(\.id).joined(separator: ",") + "|" + (CustomToken.reference(kind) ?? "")
        }

        /// O contrato (ou o emissor) como a tela mostra.
        public var reference: String { CustomToken.reference(kind) ?? "" }

        /// A rede quando a linha tem uma so.
        public var chain: Chain? { chains.count == 1 ? chains.first : nil }

        /// O contrato encurtado para a linha ("0x1234…abcd"); o inteiro fica no Adicionar moeda.
        public var shortReference: String { ContractLookup.shortened(reference) }

        /// A moeda cuja logo esta linha fora da lista verificada pode mostrar, ou nil (as letras). Pentest de 15/12/2026, D9:
        /// pela regra inteira de `TokenLogoPolicy` (a lista embarcada reconhecendo o contrato, e nunca com o token suspeito, com
        /// alto risco ja visto no leitor de contrato, ou com `TokenSafety.reasons`: imitacao, link, isca), e nao so pelo
        /// `coinID` e a imitacao. As telas mostram so a logo que vai dentro do app por ela, nunca a baixada.
        public func logoID(list: CoinList?, memory: ContractReadingMemory = .session) -> String? {
            guard source != .listed, let asset, let coinID,
                  let id = TokenLogoPolicy.logoID(for: asset, catalog: list, suspicious: imitates, memory: memory), id == coinID
            else { return nil }
            return id
        }

        public init(source: Source, asset: Asset?, chains: [Chain], kind: Asset.Kind, coinID: String?, imitates: Bool) {
            self.source = source
            self.asset = asset
            self.chains = chains
            self.kind = kind
            self.coinID = coinID
            self.imitates = imitates
        }
    }

    // MARK: A porta

    /// O tamanho dos contratos e emissores das redes com moeda custom: o r... do XRP Ledger (25) ate o cru da TON com a
    /// masterchain ("-1:" e 64 hexadecimais, 67). Fora disso, nem a porta do segredo precisa rodar.
    static let lengths = 25...67

    /// O texto nao traz segredo: nem a frase (inteira, um pedaco, a chinesa sem espaco, o SeedQR), nem a chave privada (com
    /// enfeite ou rotulo), nem os 64 hexadecimais que em rede nenhuma desta busca sao contrato. As mesmas regras do campo de
    /// endereco (`PhraseGuard` no iPhone, `Envio.ehSegredo` no Android) e do texto livre.
    public static func passesSecretGate(_ raw: String) -> Bool {
        let text = PrivateKeyGuard.visible(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        if PrivateKeyGuard.looksLikeSecretInAddressField(text) { return false }
        if PrivateKeyGuard.looksLikePrivateKey(text) { return false }
        if PrivateKeyGuard.looksLikeHexKey(text, on: nil) { return false }
        if PrivateKeyGuard.containsSecret(text) { return false }
        return true
    }

    /// As redes de `chains` em que o texto e um contrato (ou emissor) valido, na ordem de `Chain.all`. Vazio com segredo, com
    /// espaco no meio ou fora do tamanho. O contrato ja da lista verificada entra com ela em `listed`; o que nao e token (o mint
    /// do SOL embrulhado, um programa da Solana, a nativa com cara de contrato) fica de fora.
    public static func candidates(_ raw: String, chains: [Chain]) -> [Candidate] {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard lengths.contains(text.count), !text.contains(where: { $0.isWhitespace }), passesSecretGate(text) else { return [] }
        let wanted = Set(chains.map(\.id))
        var out: [Candidate] = []
        for chain in Chain.all where wanted.contains(chain.id) && CustomToken.supports(chain) {
            if CustomToken.usesIssuer(chain) {
                guard isIssuer(text, chain: chain) else { continue }
                let listed = TokenRegistry.tokens.filter { token in
                    guard token.chainID == chain.id, case .issued(_, let issuer) = token.kind else { return false }
                    return issuer == text
                }
                out.append(Candidate(chain: chain, kind: .issued(code: "", issuer: text), listed: listed))
                continue
            }
            do {
                out.append(Candidate(chain: chain, kind: try CustomToken.kind(chain: chain, address: text), listed: []))
            } catch CustomToken.Problem.alreadyListed(let asset) {
                out.append(Candidate(chain: chain, kind: asset.kind, listed: [asset]))
            } catch {
                continue
            }
        }
        return out
    }

    /// O emissor sozinho: r... classico do XRP Ledger (sem tag) ou G... da Stellar.
    static func isIssuer(_ text: String, chain: Chain) -> Bool {
        switch chain.family {
        case .xrpl: return text.hasPrefix("r") && (25...35).contains(text.count) && XRPLAddress.accountID(text) != nil
        case .stellar: return text.hasPrefix("G") && StellarAccountID(address: text) != nil
        default: return false
        }
    }

    /// O texto tem o formato de um contrato (ou emissor) em alguma rede com moeda custom: a tela troca a busca por nome pelas
    /// linhas daqui.
    public static func looksLikeContract(_ raw: String) -> Bool {
        !candidates(raw, chains: Chain.all).isEmpty
    }

    // MARK: A resposta

    /// O que o aparelho ja sabe deste contrato nas redes `chains`, sem rede. `custom`: as moedas custom salvas. `held`: os
    /// tokens fora da lista que a carteira tem (com a suspeita de cada um). `traded`: os usados numa troca ou ordem. `list`: a
    /// lista do CoinGecko de dentro do app (nil: ainda nao lida). Uma linha por rede, na ordem de confianca e, em cada grupo, na
    /// ordem das redes; sem nada e com o formato valido, a linha `.unknown`.
    public static func resolveOffline(_ text: String, chains: [Chain], custom: [Asset], held: [UnlistedHolding] = [],
                                      traded: [Asset] = [], list: CoinList?) -> [Match] {
        let found = candidates(text, chains: chains)
        guard !found.isEmpty else { return [] }
        var listed: [Match] = []
        var saved: [Match] = []
        var holding: [Match] = []
        var used: [Match] = []
        var catalog: [Match] = []
        var pending: [Candidate] = []
        // Um token suspeito com este contrato numa das redes: a resposta inteira fica sem a linha de buscar na rede.
        var blocked = false
        for candidate in found {
            let chain = candidate.chain
            // 1. A lista verificada: o ativo dela, e mais nada nesta rede.
            if !candidate.listed.isEmpty {
                listed += candidate.listed.map { asset in
                    Match(source: .listed, asset: asset, chains: [chain], kind: asset.kind, coinID: asset.coingeckoID, imitates: false)
                }
                if !candidate.isIssuer { continue }
            }
            // 2. As custom.
            let customHere = custom.filter { $0.chainID == chain.id && same($0.kind, candidate.kind, chain) }
            if !customHere.isEmpty {
                saved += customHere.map { asset in
                    Match(source: .custom, asset: asset, chains: [chain], kind: asset.kind,
                          coinID: confirmedID(asset, list: list), imitates: TokenSafety.imitates(asset))
                }
                continue
            }
            // XRP Ledger e Stellar: o emissor sozinho acha so a lista e as custom.
            if candidate.isIssuer { continue }
            // 3. Os que a carteira tem. O suspeito tira a rede.
            let heldHere = held.filter { $0.asset.chainID == chain.id && same($0.asset.kind, candidate.kind, chain) }
            if heldHere.contains(where: \.isSuspicious) {
                blocked = true
                continue
            }
            if let first = heldHere.first {
                holding.append(Match(source: .held, asset: first.asset, chains: [chain], kind: first.asset.kind,
                                     coinID: confirmedID(first.asset, list: list), imitates: false))
                continue
            }
            // 4. Os usados numa troca ou ordem. Imitando um protegido: fora, como o suspeito.
            if let usedHere = traded.first(where: { $0.chainID == chain.id && $0.origin != nil && same($0.kind, candidate.kind, chain) }) {
                if TokenSafety.imitates(usedHere) {
                    blocked = true
                    continue
                }
                used.append(Match(source: .traded, asset: usedHere, chains: [chain], kind: usedHere.kind,
                                  coinID: confirmedID(usedHere, list: list), imitates: false))
                continue
            }
            // 5. A lista de dentro do app, sem a que imita.
            if let list, let entry = catalogEntry(chain: chain, kind: candidate.kind, list: list),
               !TokenSafety.imitates(symbol: entry.coin.symbol, name: entry.coin.name, chainID: chain.id, kind: candidate.kind) {
                let asset = Asset(chainID: chain.id, kind: candidate.kind, symbol: entry.coin.symbol, name: entry.coin.name, decimals: 0,
                                  coingeckoID: entry.coin.id, isStablecoin: false, origin: .discovered)
                catalog.append(Match(source: .catalog, asset: asset, chains: [chain], kind: candidate.kind, coinID: entry.coin.id,
                                     imitates: false))
                continue
            }
            pending.append(candidate)
        }
        let matches = listed + saved + holding + used + catalog
        guard matches.isEmpty, !blocked, let first = pending.first else { return matches }
        // Uma linha so, com as redes em que o formato vale (a mesma forma canonica em todas: uma familia so por texto).
        let networks = pending.filter { $0.kind == first.kind }.map(\.chain)
        return [Match(source: .unknown, asset: nil, chains: networks, kind: first.kind, coinID: nil, imitates: false)]
    }

    // MARK: Comparacao

    /// O mesmo contrato nesta rede: na EVM sem olhar a caixa; na TON pela conta (EQ, UQ e a forma crua sao a mesma); nas outras,
    /// exato. Na XRP Ledger e na Stellar, o mesmo emissor (o codigo vazio do candidato vale qualquer codigo).
    static func same(_ a: Asset.Kind, _ b: Asset.Kind, _ chain: Chain) -> Bool {
        switch (a, b) {
        case (.token(let x), .token(let y)):
            return sameContract(x, y, chain)
        case (.issued(let codeA, let issuerA), .issued(let codeB, let issuerB)):
            return issuerA == issuerB && (codeA.isEmpty || codeB.isEmpty || codeA.uppercased() == codeB.uppercased())
        default:
            return false
        }
    }

    static func sameContract(_ a: String, _ b: String, _ chain: Chain) -> Bool {
        switch chain.family {
        case .evm:
            return a.lowercased() == b.lowercased()
        case .ton:
            guard case .success(let x) = TONAddress.parse(a), case .success(let y) = TONAddress.parse(b) else { return a == b }
            return x.address == y.address
        default:
            return a == b
        }
    }

    /// O id que a lista de dentro do app da a este contrato nesta rede (e so ele), ou nil.
    static func confirmedID(_ asset: Asset, list: CoinList?) -> String? {
        guard let list, let chain = asset.chain else { return nil }
        return catalogEntry(chain: chain, kind: asset.kind, list: list)?.coin.id
    }

    /// A moeda da lista de dentro do app com exatamente este contrato nesta rede, pelas mesmas conferencias de `coin(id:)`
    /// (id valido, nome e simbolo limpos, simbolo protegido so com o id da lista, contrato fora da lista verificada). Na TON, o
    /// contrato da lista pode estar em qualquer forma (EQ, UQ, crua): as tres sao tentadas e conferidas pela conta.
    public static func catalogEntry(chain: Chain, kind: Asset.Kind, list: CoinList) -> (coin: CatalogCoin, network: CatalogCoin.Network)? {
        guard case .token(let contract) = kind else { return nil }
        let keys: [String]
        switch chain.family {
        case .evm:
            keys = [contract.lowercased()]
        case .ton:
            guard case .success(let parsed) = TONAddress.parse(contract) else { return nil }
            let address = parsed.address
            // A lista guarda o contrato da TON so no alfabeto do base64 de URL ou cru (`CoinCatalog.shape`); o cru, em
            // hexadecimal minusculo ou maiusculo.
            keys = [address.friendly(bounceable: true), address.friendly(bounceable: false), address.raw, address.raw.uppercased()]
        default:
            keys = [contract]
        }
        for key in keys {
            guard let id = list.byContract["\(chain.id):\(key)"], let coin = list.coin(id: id),
                  let network = coin.networks.first(where: { $0.chainID == chain.id }),
                  sameContract(network.contract, contract, chain)
            else { continue }
            return (coin, network)
        }
        return nil
    }

    /// "0x1234…abcd": o comeco e o fim, para a linha. O contrato inteiro aparece no Adicionar moeda.
    public static func shortened(_ text: String) -> String {
        guard text.count > 14 else { return text }
        return String(text.prefix(6)) + "…" + String(text.suffix(4))
    }
}
