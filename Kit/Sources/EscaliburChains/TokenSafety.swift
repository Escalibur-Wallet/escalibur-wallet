import EscaliburCore
import Foundation

/// O que a carteira acha de um token que nao esta na lista conferida.
///
/// Token fora da lista aparece, porque e da conta do dono, mas o nome e o simbolo vieram
/// de quem criou o contrato, e qualquer um cria token com qualquer nome. O golpe mais
/// comum que chega sozinho numa carteira e o token-isca: nome com um site ("claim at
/// www..."), simbolo igual ao do USDT com outro contrato, ou poeira mandada sem ninguem
/// pedir para o endereco aparecer no historico. Esses ficam atras de "Mostrar
/// suspeitos". A conferencia e local, sem rede: so texto, saldo e o que a fonte disse.
public enum TokenSafety {
    public enum Reason: String, Codable, Sendable, Hashable, CaseIterable {
        /// Nome ou simbolo com endereco de site, @ de rede social ou "://".
        case link
        /// Palavra de isca: claim, visit, reward, airdrop, bonus, voucher e parecidas.
        case bait
        /// Simbolo que, depois de desfazer letras parecidas, e o de uma stablecoin, de
        /// uma moeda nativa ou de um token da lista nesta rede, com outro contrato.
        case imitation
        /// Menos de um milesimo de unidade, chegado sem pedir (rede onde qualquer um
        /// manda token para qualquer endereco).
        case dust
        /// A propria fonte marcou como golpe (lista negra da tonapi, reputacao do
        /// Blockscout).
        case flaggedBySource
        /// Caractere invisivel ou de direcao de texto no nome ou no simbolo.
        case hiddenCharacters
    }

    /// Os motivos para esconder o token. Vazio: aparece em "Outros tokens", ainda
    /// marcado como nao verificado.
    ///
    /// `unsolicited`: na rede, um token pode chegar sem o dono pedir (EVM, Solana, Tron,
    /// TON). No XRP Ledger e na Stellar so chega com linha de confianca aberta pelo dono.
    public static func reasons(
        symbol: String, name: String, chainID: String, kind: Asset.Kind, amount: BigUInt, decimals: Int,
        unsolicited: Bool, flaggedBySource: Bool = false
    ) -> [Reason] {
        var out: [Reason] = []
        let texts = [symbol, name]
        if texts.contains(where: hasHiddenCharacters) { out.append(.hiddenCharacters) }
        if texts.contains(where: hasLink) { out.append(.link) }
        if texts.contains(where: hasBait) { out.append(.bait) }
        // Letra de outro alfabeto no simbolo, onde token chega sem pedir: imitacao mesmo
        // sem casar com um simbolo protegido (pentest de 14/10/2026, B2).
        if imitates(symbol: symbol, name: name, chainID: chainID, kind: kind) || (unsolicited && hasForeignLetters(symbol)) {
            out.append(.imitation)
        }
        if unsolicited, isDust(amount, decimals: decimals) { out.append(.dust) }
        if flaggedBySource { out.append(.flaggedBySource) }
        return out
    }

    /// So o texto: caractere escondido, link e isca. Para listas publicas (a busca de
    /// Receber), onde nao ha saldo, rede nem contrato a comparar.
    public static func textReasons(symbol: String, name: String) -> [Reason] {
        var out: [Reason] = []
        let texts = [symbol, name]
        if texts.contains(where: hasHiddenCharacters) { out.append(.hiddenCharacters) }
        if texts.contains(where: hasLink) { out.append(.link) }
        if texts.contains(where: hasBait) { out.append(.bait) }
        return out
    }

    /// Simbolo que nenhuma moeda fora da lista usa em lugar nenhum: as stablecoins, as
    /// nativas e os de todos os tokens da lista, em qualquer rede.
    public static func isProtectedAnywhere(_ symbol: String) -> Bool {
        let key = protectedKey(symbol)
        guard !key.isEmpty else { return false }
        return protectedEverywhere.contains(key)
    }

    static let protectedEverywhere: Set<String> = {
        var out = Set(TokenRegistry.tokens.map { normalizedSymbol($0.symbol) })
        out.formUnion(Chain.all.map { normalizedSymbol($0.nativeSymbol) })
        out.formUnion(alwaysProtected)
        return Set(out.map(foldZero))
    }()

    /// Protegidos sempre, em toda rede. USDT0 (01/12/2026, A2): a lista guarda o USDT0 da
    /// Tether com o nome curto USDT, entao "USDT0" e "USD₮0" (que a normalizacao le como USDT0)
    /// passavam limpos num contrato qualquer. Os da lista continuam isentos pelo contrato
    /// (`imitates` sai antes, em `TokenRegistry.listed`). Em toda rede da carteira onde a
    /// Tether publica um USDT0 (docs.usdt0.to, "Deployments", conferido em 02/12/2026:
    /// Arbitrum, Optimism, Polygon, Plasma, Unichain e X Layer; na Ethereum so o adaptador do
    /// USDT), ele ja esta na lista; nas outras (Base, BNB, Avalanche, Linea, Sonic, Celo), um
    /// "USDT0" nao e da Tether. O XAUT0 nao entra aqui: o XAUt0 de verdade circula fora da
    /// lista (Arbitrum, Polygon, Celo, Plasma, Avalanche); ver `listedVariants`.
    static let alwaysProtected: Set<String> = ["USDT", "USDC", "BTC", "ETH", "WETH", "WBTC", "USDT0"]

    /// O nome da rede OFT da Tether de um simbolo da lista, protegido so nas redes em que a
    /// lista tem esse simbolo: o XAUt0 da Tether e o "XAUT" da lista na BNB, e na Ethereum o
    /// XAUT original faz as vezes dele (o adaptador da rede USDT0); um "XAUt0" ali e imitacao.
    /// Nas redes fora da lista, o XAUt0 verdadeiro nao vira "imitacao" nem sai do saldo.
    static let listedVariants: [String: String] = ["XAUT": "XAUT0"]

    /// O simbolo e um de `listedVariants` (o XAUT0), protegido so em algumas redes. A busca de
    /// moedas, que vale para todas, o aceita so com o id do emissor (`CoinCatalog.acceptable`).
    public static func isListedVariant(_ symbol: String) -> Bool {
        let key = protectedKey(symbol)
        return !key.isEmpty && listedVariants.values.contains { foldZero($0) == key }
    }

    /// A chave da comparacao com os protegidos: o simbolo normalizado com 0 e O iguais.
    /// "USDTO", "XAUTO" (o O latino, o cirilico ou o grego, que a normalizacao ja le como O)
    /// imitam USDT0 e XAUT0 (segunda revisao, 02/12/2026).
    static func protectedKey(_ symbol: String) -> String { foldZero(normalizedSymbol(symbol)) }

    static func foldZero(_ key: String) -> String { key.replacingOccurrences(of: "0", with: "O") }

    /// Redes em que um token chega sem o dono pedir.
    public static func arrivesUnsolicited(_ chain: Chain) -> Bool {
        switch chain.family {
        case .evm, .solana, .tron, .ton, .sui, .aptos, .cardano, .polkadot, .near: return true
        case .xrpl, .stellar, .utxo: return false
        }
    }

    // MARK: Regras

    /// Sites, arrobas e esquemas de URL. "USDC.e" e "BUSD.e" (pontes conhecidas) nao
    /// casam: o dominio pede pelo menos duas letras depois do ponto.
    static func hasLink(_ text: String) -> Bool {
        let lower = fold(text).lowercased()
        if lower.contains("://") || lower.contains("www") || lower.contains("t.me/") || lower.contains("@") { return true }
        return lower.range(of: #"[a-z0-9-]{2,}\.[a-z]{2,}(\b|/)"#, options: .regularExpression) != nil
    }

    static let baitWords = [
        "claim", "visit", "reward", "airdrop", "voucher", "bonus", "gift", "giveaway", "redeem", "eligible", "unlock",
        "access", "distribution", "free", "winner", "prize", "swap your", "bridge for", "swap for",
        "resgate", "resgatar", "recompensa", "brinde", "ganhe", "premio", "prêmio",
    ]

    static func hasBait(_ text: String) -> Bool {
        let lower = fold(text).lowercased()
        if baitWords.contains(where: { lower.contains($0) }) { return true }
        // Emoji e simbolos graficos (✅, 🎁, 💵) sao marca registrada da isca.
        return text.unicodeScalars.contains { scalar in
            scalar.properties.generalCategory == .otherSymbol && !["₮"].contains(Character(scalar))
        }
    }

    static func hasHiddenCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { invisible.contains($0) || ($0.properties.generalCategory == .format) }
    }

    static let invisible = CharacterSet(charactersIn: "\u{200B}\u{200C}\u{200D}\u{2060}\u{FEFF}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}\u{200E}\u{200F}")

    /// Menos de 0,001 unidade, e mais que zero.
    static func isDust(_ amount: BigUInt, decimals: Int) -> Bool {
        guard !amount.isZero, decimals >= 3, decimals <= 36 else { return false }
        return amount * BigUInt(1000) < BigUInt.power(of: 10, decimals)
    }

    /// Simbolos que nenhum token fora da lista pode usar: os das stablecoins da lista
    /// (USDT, USDC, DAI...), os das moedas nativas (ETH, SOL, TRX...) e os dos tokens da
    /// lista na mesma rede.
    ///
    /// Alem do simbolo igual, o que se le como um protegido sem ser (pentest final, C4):
    /// o NOME igual ao nome ou ao simbolo de um protegido ("Tether USD" com o simbolo
    /// "TUSDX"), o simbolo que e o nome de um protegido ("TETHER", "BITCOIN"), o comeco
    /// de uma stablecoin ("USD") e a stablecoin com letra repetida ("USDTT", "UUSDC").
    /// Ficam de fora, de proposito, o protegido com uma letra a mais ou a menos nas
    /// pontas (aUSDC, USDC.e, LUSD, stETH sao tokens de verdade) e o comeco de WBTC, WETH,
    /// BTC e ETH (WBT e a moeda da WhiteBIT): a medida contra a lista embarcada esta no
    /// teste `nearMissFalsePositives`.
    public static func imitates(symbol: String, name: String = "", chainID: String, kind: Asset.Kind) -> Bool {
        let key = protectedKey(symbol)
        guard TokenRegistry.listed(chainID: chainID, kind: kind) == nil else { return false }
        if case .token(let contract) = kind {
            if officialOutsideList.contains("\(chainID):\(contract)") { return false }
            if officialBridged.contains("\(chainID):\(contract.lowercased())") { return false }
        }
        let symbols = protectedSymbols(chainID: chainID)
        if !key.isEmpty, symbols.contains(key) { return true }
        let names = protectedNames(chainID: chainID)
        let nameKey = protectedKey(name)
        if nameKey.count >= nearMissMinimum, names.contains(nameKey) || symbols.contains(nameKey) { return true }
        guard key.count >= nearMissMinimum else { return false }
        if names.contains(key) { return true }
        let stables = stableKeys
        if stables.contains(where: { $0.count > key.count && $0.hasPrefix(key) }) { return true }
        let collapsed = collapseRepeats(key)
        return collapsed != key && strongKeys.contains { $0.count >= 4 && collapseRepeats($0) == collapsed }
    }

    /// A moeda custom ou o token que chegou imita um protegido, pelo que esta salvo (simbolo e
    /// nome ja limpos). A moeda custom passa por aqui em toda tela: o aviso de quando ela foi
    /// adicionada nao pode sumir depois de salva (pentest final, C3). Da lista e nativa: nunca.
    public static func imitates(_ asset: Asset) -> Bool {
        guard asset.origin != nil else { return false }
        return imitates(symbol: asset.symbol, name: asset.name, chainID: asset.chainID, kind: asset.kind)
    }

    /// Abaixo de 3 caracteres, nome e simbolo nao entram nas regras do quase igual.
    static let nearMissMinimum = 3

    /// As stablecoins da lista e as protegidas em toda rede, sem BTC, ETH, WBTC e WETH: so o
    /// comeco delas ("USD") conta como imitacao.
    static let stableKeys: Set<String> = {
        var out = Set(TokenRegistry.tokens.filter(\.isStablecoin).map { protectedKey($0.symbol) })
        out.formUnion(["USDT", "USDC", "USDT0"].map(protectedKey))
        return out
    }()

    /// As stablecoins e as protegidas em toda rede: a letra repetida de qualquer uma delas.
    static let strongKeys: Set<String> = stableKeys.union(alwaysProtected.map(protectedKey))

    /// "USDTT", "UUSDT" e "USDDT" viram "USDT": letras seguidas iguais contam como uma.
    static func collapseRepeats(_ key: String) -> String {
        var out = ""
        for character in key where out.last != character { out.append(character) }
        return out
    }

    /// Os nomes que nenhum token fora da lista pode usar nesta rede, na chave de `protectedKey`:
    /// os das stablecoins da lista, os dos tokens da lista na mesma rede, os das moedas nativas
    /// e os de sempre. O nome com parenteses ("Tether (Binance-Peg)") entra inteiro e sem eles.
    static func protectedNames(chainID: String) -> Set<String> {
        var out = alwaysProtectedNames
        for token in TokenRegistry.tokens where token.isStablecoin || token.chainID == chainID {
            out.formUnion(nameKeys(token.name))
        }
        for chain in Chain.all { out.formUnion(nameKeys(chain.nativeName)) }
        return out
    }

    static let alwaysProtectedNames: Set<String> = Set(
        ["Tether", "Tether USD", "TetherUS", "USD Coin", "Bitcoin", "Ethereum", "Ether", "Wrapped Ether", "Wrapped Bitcoin"].flatMap(nameKeys)
    )

    static func nameKeys(_ name: String) -> [String] {
        var bare = name
        while let open = bare.firstIndex(of: "("), let close = bare[open...].firstIndex(of: ")") { bare.removeSubrange(open...close) }
        return [protectedKey(name), protectedKey(bare)].filter { $0.count >= nearMissMinimum }
    }

    /// Stablecoins oficiais em redes cuja lista ainda nao tem token (a carteira so envia a
    /// moeda nativa delas): nao sao imitacao, mesmo com o simbolo protegido. Continuam
    /// "nao verificadas" na tela. Fontes dos emissores, conferidas em 04/10/2026:
    /// developers.circle.com "USDC contract addresses" (Sui, Aptos, Polkadot Asset Hub e
    /// NEAR) e tether.to "Supported protocols" (Aptos, Polkadot Asset Hub e NEAR).
    public static let officialOutsideList: Set<String> = [
        "sui:0xdba34672e30cb065b1f93e3ab55318768fd6fef66c15942c9f7cb846e2f900e7::usdc::USDC",
        "aptos:0xbae207659db88bea0cbead6da0ed00aac12edcdda169e591cd41c94180b46f3b",
        "aptos:0x357b0b74bc833e95a115ad22604854d6b0fca151cecd94111770e5d6ffc9dc2b",
        // Polkadot Asset Hub: USDC (Circle, ativo 1337) e USDt (Tether, ativo 1984).
        "polkadot:1337", "polkadot:1984",
        // NEAR: USDC (Circle) e USDt (Tether).
        "near:17208628f84f5d6ad33f0da3bbbeb27ffcb398eac501a31bd6ad2011e36133a1", "near:usdt.tether-token.near",
    ]

    /// Tokens oficiais de ponte, de embrulho da rede ou do proprio emissor, fora da lista conferida, cujo SIMBOLO ou NOME no
    /// contrato e o de um protegido: nao sao imitacao (revisao de 08/12/2026: a regra do nome marcava o USDC.e "USD Coin" da
    /// Avalanche, e a do simbolo, o USDC.e da Optimism, da Polygon e da Arbitrum, que devolvem "USDC"). Continuam "nao
    /// verificados" na tela: so deixam de ser chamados de imitacao. Pelo contrato exato (rede e endereco em minusculas), nunca
    /// pelo nome ou pelo simbolo: outro contrato com o mesmo simbolo e o mesmo nome, na mesma rede, continua imitacao.
    ///
    /// Cada um conferido em duas fontes em 08/12/2026: (1) a lista ou a documentacao oficial do emissor ou da ponte, citada no
    /// grupo; (2) `symbol()`, `name()` e `decimals()` lidos do contrato em dois RPCs, iguais nos dois. O que nao fechou nas duas
    /// ficou de fora (o WBTC 0x0555e30d na Avalanche, na BNB, na Sonic e na Base, sem endereco publicado pela BitGo; o BTC.b
    /// da Arbitrum, fora da lista da Lombard; o USD₮0 da Stargate na Base; o USDC 0x74b7f163 da X Layer; o TUSD e o DAI
    /// Binance-Peg da BNB; o "BTC" 0xd629eb00 da Celo).
    public static let officialBridged: Set<String> = [
        // Avalanche Bridge: `avalanche_contract_address.json` do repositorio ava-labs/avalanche-bridge-resources.
        "avalanche:0xa7d7079b0fead91f3e65f86e8915cb59c1a4c664", // USDC.e, "USD Coin"
        "avalanche:0xc7198437980c041c805a1edcba50c1ce5db95118", // USDT.e, "Tether USD"
        "avalanche:0x49d5c2bdffac6ce2bfdb6640f4f80f226bc10bab", // WETH.e, "Wrapped Ether"
        "avalanche:0x50b7545627a5162f82a992c33b87adc75187b218", // WBTC.e, "Wrapped BTC"
        "avalanche:0xd586e7f844cea2f87f50152665bcbc2c279d8d70", // DAI.e, "Dai Stablecoin"
        "avalanche:0x19860ccb0a68fd4213ab9d8266f7bbf05a8dde98", // BUSD.e, "Binance USD"
        // Superchain Token List (static.optimism.io/optimism.tokenlist.json, repositorio ethereum-optimism.github.io).
        "optimism:0x7f5c764cbc14f9669b88837ca1490cca17c31607", // USDC (USDC.e na lista), "USD Coin"
        "optimism:0x94b008aa00579c1307b0ef2c499ad98a8ce58e58", // USDT, "Tether USD"
        "optimism:0xda10009cbd5d07dd0cecc66161fc93d7c9000da1", // DAI, "Dai Stablecoin"
        "base:0x50c5725949a6f0c72e6c4a641f24049a917db0cb", // DAI, "Dai Stablecoin"
        "base:0xfde4c96c8593536e31f229ea8f37b2ada2699bb2", // USDT, "Tether USD"
        "unichain:0x588ce4f028d8e7b53b687865d6a67b3a54c75518", // USDT, "Tether USD"
        "unichain:0x927b51f251480a681271180da4de28d44ec4afb8", // WBTC, "Wrapped BTC" (tambem na documentacao da Unichain)
        "celo:0xd221812de1bd094f35587ee8e174b07b6167d9af", // WETH, "Wrapped Ether (Celo native bridge)"
        "celo:0x8ac2901dd8a1f17a1a4768a6ba4c3751e3995b2d", // WBTC, "Wrapped BTC (Celo native bridge)"
        // Documentacao da Unichain (contract addresses): o WETH9 da rede e o wBTC OFT.
        "unichain:0x4200000000000000000000000000000000000006", // WETH, "Wrapped Ether"
        "unichain:0x0555e30da8f98308edb960aa94c0db47230d2b9c", // WBTC, "Wrapped BTC"
        // Lista da Arbitrum (tokenlist.arbitrum.io, Arb Whitelist Era).
        "arbitrum:0xff970a61a04b1ca14834a43f5de4533ebddb5cc8", // USDC (USDC.e na lista), "USD Coin (Arb1)"
        "arbitrum:0xda10009cbd5d07dd0cecc66161fc93d7c9000da1", // DAI, "Dai Stablecoin"
        // Lista da Polygon (repositorio maticnetwork/polygon-token-list, defaultTokens.json): ponte PoS, e a LxLy na X Layer
        // (rede 3 da lista, conferida no `networkID()` da ponte na X Layer, que da este WETH em `WETHToken()`).
        "polygon:0x2791bca1f2de4661ed88a30c99a7a9449aa84174", // USDC (USDC.e na lista), "USD Coin (PoS)"
        "polygon:0x7ceb23fd6bc0add59e62ac25578270cff1b9f619", // WETH, "Wrapped Ether"
        "polygon:0x8f3cf7ad23cd3cadbd9735aff958023239c6a063", // DAI, "(PoS) Dai Stablecoin"
        "xlayer:0x5a77f1443d16ee5761d310e38b62f77f726bc71c", // WETH, "Wrapped Ether"
        // OKX, operadora da X Layer (ajuda "USDT0 FAQ": o USDT antigo da X Layer), e a ponte LxLy na rede.
        "xlayer:0x1e4a5963abfd975d8c9021ce480b42188849d41d", // USDT, "Tether USD"
        // Lista da Linea (repositorio Consensys/linea-token-list), ponte canonica.
        "linea:0xa219439258ca9da29e9cc4ce5596924745e12b93", // USDT, "Tether USD"
        "linea:0x4af15ec2a0bd43db75dd04e62faa3b8ef36b00d5", // DAI, "Dai Stablecoin"
        "linea:0x3aab2285ddcddad8edf438c1bab47e1a9d05a9b4", // WBTC, "Wrapped BTC"
        // Documentacao da Sonic (contract addresses).
        "sonic:0x50c42deacd8fc9773493ed674b675be577f2634b", // WETH, "Wrapped Ether on Sonic"
        "sonic:0x6047828dc181963ba44974801ff68e538da5eaf9", // USDT, "Tether USD"
        // Documentacao da Plasma (ecosystem contracts, Stargate `OFTTokenETH`).
        "plasma:0x9895d81bb462a195b4922ed7de0e3acd007c32cb", // WETH, "WETH"
        // Lombard, emissora do BTC.b (docs.lombard.finance, smart contracts).
        "avalanche:0x152b9d0fdc40c096757f570a51e494bd4b943e50", // BTC.b, "Bitcoin"
        "ethereum:0xb0f70c0bd6fd87dbeb7c10dc692a2a6106817072", // BTC.b, "Bitcoin"
        // Overnight, emissora (docs.overnight.fi, contract addresses).
        "optimism:0x73cb180bf0521828d8849bc8cf2b920918e23032", // USD+
        "base:0xb79dd08ea68a908a97220c76d19a6aa9cbde4376", // USD+
        "linea:0xb79dd08ea68a908a97220c76d19a6aa9cbde4376", // USD+
        "bnb:0xe80772eaf6e2e18b651f160bc9158b2a5cafca65", // USD+
        "polygon:0x236eec6359fb44cce8f97e99387aa7f8cd5cde1f", // USD+
        "sonic:0x53e24706d6642ca495498557415b1af7a025d8da", // USD+
        "arbitrum:0xb1084db8d3c05cebd5fa9335df95ee4b8a0edc30", // USDT+
        "bnb:0x5335e87930b410b8c5bb4d43c3360aca15ec0c8c", // USDT+
        "linea:0x1e1f509963a6d33e169d9497b11c7dbfe73b7f13", // USDT+
        "base:0x85483696cc9970ad9edd786b2c5ef735f38d156f", // USDC+
        // Wormhole (Portal): o endereco da ponte em cada rede na documentacao (wormhole.com/docs, contract addresses), e a
        // ponte confirmando o token na rede: `isWrappedAsset` verdadeiro e `wrappedAsset(chainId(), nativeContract())` igual a
        // ele, com a origem no USDC, no USDT, no WETH ou no WBTC da Ethereum, ou no USDT da Tether na Solana.
        "avalanche:0xb24ca28d4e2742907115fecda335b40dbda07a4c", // USDC (USDC da Ethereum)
        "avalanche:0xf0ff231e3f1a50f83136717f287adab862f89431", // USDT (USDT da Solana)
        "bnb:0xb04906e95ab5d797ada81508115611fee694c2b3", // USDC (USDC da Ethereum)
        "bnb:0x524bc91dc82d6b90ef29f76a3ecaabafffd490bc", // USDT (USDT da Ethereum)
        "celo:0x37f750b7cc259a2f741af45294f6a16572cf5cad", // USDC (USDC da Ethereum)
        "celo:0x66803fb87abd4aac3cbb3fad7c3aa01f6f3fb207", // WETH (WETH da Ethereum)
        "ethereum:0x1cdd2eab61112697626f7b4bb0e23da4febf7b7c", // USDT (USDT da Solana)
        "polygon:0x4318cb63a2b8edf2de971e2f17f77097e499459d", // USDC (USDC da Ethereum)
        "polygon:0x9417669fbf23357d2774e9d421307bd5ea1006d2", // USDT (USDT da Ethereum)
        "polygon:0x3553f861dec0257bada9f8ed268bf0d74e45e89c", // USDT (USDT da Solana)
        "polygon:0x5d49c278340655b56609fdf8976eb0612af3a0c3", // WBTC (WBTC da Ethereum)
    ]

    /// C5 (B8, 08/12/2026): o nome da ponte de cada embrulhado de `officialBridged` que circula com o simbolo puro ("USDC",
    /// "USDT", "WETH"). A tela mostra o nome ao lado da rede (linha de apoio da lista, detalhe do token, seletor da troca), sem
    /// mudar o simbolo. So os de ponte: o token do proprio emissor (BTC.b da Lombard, USD+ da Overnight) e o WETH9 da rede nao
    /// entram. Nome proprio, sem traducao. "rede:contrato" em minusculas, como `officialBridged`.
    public static let bridgeNames: [String: String] = [
        "avalanche:0xa7d7079b0fead91f3e65f86e8915cb59c1a4c664": "Avalanche Bridge",
        "avalanche:0xc7198437980c041c805a1edcba50c1ce5db95118": "Avalanche Bridge",
        "avalanche:0x49d5c2bdffac6ce2bfdb6640f4f80f226bc10bab": "Avalanche Bridge",
        "avalanche:0x50b7545627a5162f82a992c33b87adc75187b218": "Avalanche Bridge",
        "avalanche:0xd586e7f844cea2f87f50152665bcbc2c279d8d70": "Avalanche Bridge",
        "avalanche:0x19860ccb0a68fd4213ab9d8266f7bbf05a8dde98": "Avalanche Bridge",
        "optimism:0x7f5c764cbc14f9669b88837ca1490cca17c31607": "Optimism Bridge",
        "optimism:0x94b008aa00579c1307b0ef2c499ad98a8ce58e58": "Optimism Bridge",
        "optimism:0xda10009cbd5d07dd0cecc66161fc93d7c9000da1": "Optimism Bridge",
        "base:0x50c5725949a6f0c72e6c4a641f24049a917db0cb": "Base Bridge",
        "base:0xfde4c96c8593536e31f229ea8f37b2ada2699bb2": "Base Bridge",
        "unichain:0x588ce4f028d8e7b53b687865d6a67b3a54c75518": "Unichain Bridge",
        "unichain:0x927b51f251480a681271180da4de28d44ec4afb8": "Unichain Bridge",
        "unichain:0x0555e30da8f98308edb960aa94c0db47230d2b9c": "LayerZero",
        "celo:0xd221812de1bd094f35587ee8e174b07b6167d9af": "Celo Bridge",
        "celo:0x8ac2901dd8a1f17a1a4768a6ba4c3751e3995b2d": "Celo Bridge",
        "arbitrum:0xff970a61a04b1ca14834a43f5de4533ebddb5cc8": "Arbitrum Bridge",
        "arbitrum:0xda10009cbd5d07dd0cecc66161fc93d7c9000da1": "Arbitrum Bridge",
        "polygon:0x2791bca1f2de4661ed88a30c99a7a9449aa84174": "Polygon Bridge",
        "polygon:0x7ceb23fd6bc0add59e62ac25578270cff1b9f619": "Polygon Bridge",
        "polygon:0x8f3cf7ad23cd3cadbd9735aff958023239c6a063": "Polygon Bridge",
        "xlayer:0x5a77f1443d16ee5761d310e38b62f77f726bc71c": "X Layer Bridge",
        "xlayer:0x1e4a5963abfd975d8c9021ce480b42188849d41d": "X Layer Bridge",
        "linea:0xa219439258ca9da29e9cc4ce5596924745e12b93": "Linea Bridge",
        "linea:0x4af15ec2a0bd43db75dd04e62faa3b8ef36b00d5": "Linea Bridge",
        "linea:0x3aab2285ddcddad8edf438c1bab47e1a9d05a9b4": "Linea Bridge",
        "sonic:0x50c42deacd8fc9773493ed674b675be577f2634b": "Sonic Gateway",
        "sonic:0x6047828dc181963ba44974801ff68e538da5eaf9": "Sonic Gateway",
        "plasma:0x9895d81bb462a195b4922ed7de0e3acd007c32cb": "Stargate",
        "avalanche:0xb24ca28d4e2742907115fecda335b40dbda07a4c": "Wormhole",
        "avalanche:0xf0ff231e3f1a50f83136717f287adab862f89431": "Wormhole",
        "bnb:0xb04906e95ab5d797ada81508115611fee694c2b3": "Wormhole",
        "bnb:0x524bc91dc82d6b90ef29f76a3ecaabafffd490bc": "Wormhole",
        "celo:0x37f750b7cc259a2f741af45294f6a16572cf5cad": "Wormhole",
        "celo:0x66803fb87abd4aac3cbb3fad7c3aa01f6f3fb207": "Wormhole",
        "ethereum:0x1cdd2eab61112697626f7b4bb0e23da4febf7b7c": "Wormhole",
        "polygon:0x4318cb63a2b8edf2de971e2f17f77097e499459d": "Wormhole",
        "polygon:0x9417669fbf23357d2774e9d421307bd5ea1006d2": "Wormhole",
        "polygon:0x3553f861dec0257bada9f8ed268bf0d74e45e89c": "Wormhole",
        "polygon:0x5d49c278340655b56609fdf8976eb0612af3a0c3": "Wormhole",
    ]

    /// O nome da ponte do token, quando ele e um embrulhado de `officialBridged`; `nil` para os outros (os da lista inclusive).
    public static func bridgeName(chainID: String, kind: Asset.Kind) -> String? {
        guard case .token(let contract) = kind else { return nil }
        return bridgeNames["\(chainID):\(contract.lowercased())"]
    }

    public static func bridgeName(_ asset: Asset) -> String? { bridgeName(chainID: asset.chainID, kind: asset.kind) }

    /// Letra fora do ASCII no simbolo, depois de desfazer as parecidas que o mapa conhece.
    /// "ꓴꓢꓓꓚ" (lisu), "USDϹ" (sigma lunado), "ᴜꜱᴅᴄ" (versaletes) e "ՍSDC" (armenio)
    /// imitam USDC com letras que nenhum mapa cobre inteiro. Simbolo legitimo em outro
    /// alfabeto tambem cai aqui: fica em "Mostrar suspeitos", ainda visivel.
    static func hasForeignLetters(_ symbol: String) -> Bool {
        fold(symbol).unicodeScalars.contains { !$0.isASCII && $0.properties.isAlphabetic }
    }

    /// Ja na chave de `protectedKey` (0 e O iguais).
    static func protectedSymbols(chainID: String) -> Set<String> {
        var out = Set(TokenRegistry.tokens.filter(\.isStablecoin).map { normalizedSymbol($0.symbol) })
        out.formUnion(Chain.all.map { normalizedSymbol($0.nativeSymbol) })
        let local = Set(TokenRegistry.tokens.filter { $0.chainID == chainID }.map { normalizedSymbol($0.symbol) })
        out.formUnion(local)
        out.formUnion(listedVariants.filter { local.contains($0.key) }.map(\.value))
        out.formUnion(alwaysProtected)
        return Set(out.map(foldZero))
    }

    /// O simbolo como ele se le: forma de compatibilidade do Unicode (letra de largura
    /// cheia e negrito matematico viram letra comum), cirilico e grego parecidos com
    /// latino trocados pelo latino, so letras e digitos, em maiuscula. "UЅDС" (S e C
    /// cirilicos), "$USDC" e "ＵＳＤＴ" viram "USDC" e "USDT".
    public static func normalizedSymbol(_ symbol: String) -> String {
        String(fold(symbol).uppercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII })
    }

    static func fold(_ text: String) -> String {
        let compatible = text.precomposedStringWithCompatibilityMapping
        var out = String.UnicodeScalarView()
        for scalar in compatible.unicodeScalars {
            if let latin = lookalikes[scalar] { out.append(contentsOf: latin.unicodeScalars) } else { out.append(scalar) }
        }
        return String(out)
    }

    /// Letras de outros alfabetos que, numa fonte comum, sao identicas a uma latina.
    static let lookalikes: [Unicode.Scalar: String] = {
        let pairs: [(String, String)] = [
            // Cirilico
            ("А", "A"), ("В", "B"), ("С", "C"), ("Е", "E"), ("Н", "H"), ("І", "I"), ("Ј", "J"), ("К", "K"), ("М", "M"),
            ("О", "O"), ("Р", "P"), ("Ѕ", "S"), ("Т", "T"), ("Х", "X"), ("У", "Y"), ("Ү", "Y"), ("Ԁ", "D"), ("Ԛ", "Q"), ("Ԝ", "W"),
            ("а", "a"), ("с", "c"), ("е", "e"), ("о", "o"), ("р", "p"), ("х", "x"), ("у", "y"), ("ѕ", "s"), ("і", "i"),
            ("ј", "j"), ("һ", "h"), ("ԁ", "d"), ("ԛ", "q"), ("ԝ", "w"), ("ɡ", "g"),
            // Grego
            ("Α", "A"), ("Β", "B"), ("Ε", "E"), ("Ζ", "Z"), ("Η", "H"), ("Ι", "I"), ("Κ", "K"), ("Μ", "M"), ("Ν", "N"),
            ("Ο", "O"), ("Ρ", "P"), ("Τ", "T"), ("Υ", "Y"), ("Χ", "X"), ("ο", "o"), ("ν", "v"), ("ι", "i"),
            ("υ", "u"), ("ρ", "p"), ("κ", "k"),
            // Armenio e o latino de outra forma (rodada 1 da auditoria 8)
            ("օ", "o"), ("ս", "u"), ("ո", "n"), ("հ", "h"), ("ց", "g"), ("ɑ", "a"), ("ɩ", "i"), ("ı", "i"),
            // Moedas e sinais que imitam letra
            ("₮", "T"), ("Ꭲ", "T"), ("Ꮪ", "S"), ("Ꮯ", "C"), ("Ꭰ", "D"), ("Ɗ", "D"), ("Ѕ", "S"),
        ]
        var map: [Unicode.Scalar: String] = [:]
        for (from, to) in pairs { if let scalar = from.unicodeScalars.first { map[scalar] = to } }
        return map
    }()

    // MARK: Texto que vem de fora

    /// Nome ou simbolo vindo da rede ou de um indexador, pronto para a tela: sem
    /// controle, sem caractere invisivel, sem quebra de linha, espacos juntados e
    /// cortado no limite. O texto original nao vai para a tela.
    public static func clean(_ text: String, limit: Int) -> String {
        var kept = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if invisible.contains(scalar) || scalar.properties.generalCategory == .format { continue }
            // Quebra de linha e controle viram espaco: o nome nunca ocupa duas linhas.
            if CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar) {
                kept.append(" ")
            } else {
                kept.append(scalar)
            }
        }
        let joined = String(kept).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(joined.prefix(limit))
    }

    public static let symbolLimit = 16
    public static let nameLimit = 40
}
