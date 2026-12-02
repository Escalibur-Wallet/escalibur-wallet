import EscaliburCore

/// A simulacao de compra e venda de um token EVM fora da lista, para pegar o que a leitura
/// do bytecode nao ve: o token que se compra e nao se vende (honeypot) e a taxa escondida.
///
/// Sem contrato do app: `eth_simulateV1` roda varias chamadas em sequencia, com o estado
/// passando de uma para a outra e de um bloco para o seguinte. Num endereco sorteado, com
/// saldo nativo por state override, em blocos cujo cabecalho imita o da rede real
/// (`BlockOverrides`), conferido por uma sonda (`probeCode`) contra o que a mesma sonda le
/// por `eth_call` no bloco fixado:
///
/// - bloco da compra: a sonda, `getAmountsOut` no router V2 (o que viria sem taxa), a compra
///   por `swapExactETHForTokensSupportingFeeOnTransferTokens` e `balanceOf` (o que veio);
/// - de 20 a 200 blocos vazios, explicitos, cada um com o cabecalho completo e o intervalo
///   real da rede (no minimo 1 s: o tempo do bloco e inteiro e crescente);
/// - o ultimo bloco do salto: `approve` de uma fracao sorteada do que veio (de 50% a 99,9%),
///   `getAmountsOut` da volta e o saldo do embrulhado;
/// - bloco da venda: a venda por `swapExactTokensForTokensSupportingFeeOnTransferTokens`,
///   primeira chamada do bloco, depois a sonda e o saldo de novo;
/// - venda direta, no mesmo bloco, sem router: `transfer` ao par e `swap` no par;
/// - venda por outro contrato, como a de um agregador: um encaminhador sorteado
///   (`forwarderCode`) faz `transferFrom(remetente, par, valor)`, e depois o `swap`.
///
/// Toda chamada leva o campo `gas`. As que imitam a transacao real do caminho de venda
/// (`Call.atTransactionCap`: o `approve` e a venda pelo router, a entrega e o `swap` das rotas)
/// vao com o teto de gas de uma transacao, 2^24 (`EVMTransaction.maxGasLimit`, EIP-7825): o
/// mais que uma transacao de verdade recebe nas redes com router. Sem o campo, o provedor dava
/// de 32 a 80 milhoes, e o token com `require(gasleft() > 17_000_000)` na venda passava so na
/// simulacao (terceira revisao, 02/12/2026); um gas sorteado e menor deixava passar o
/// `require(gasleft() > x && gasleft() < y)` (segunda revisao). As outras chamadas vao com o gas
/// sorteado (`Draw.gas`). O token que queima todo o gas na venda fica sem gas: status 0, venda
/// revertida. Os erros -38015 (bloco cheio) e -38013 (teto do provedor) seguem em
/// `EVMSellSimulator.saleBreakingCodes`, para o provedor que ainda responda assim: venda barrada.
///
/// A taxa de compra e 1 - veio / viria; a de venda, 1 - voltou / voltaria, em pontos-base,
/// e a de venda do resultado e a maior das rotas medidas. O impacto no preco nao entra (o
/// "viria" ja o conta); a taxa vendida no meio da transferencia (swap-back) entra.
///
/// O que continua enganando a simulacao (a tela nunca diz "pode vender"):
/// - uma lista de permitidos por `msg.sender` que inclua o Router02, o par e qualquer
///   contrato, ou o dono que bloqueia a venda depois da compra de verdade (o bloqueio por
///   `tx.origin` da `sellReverted`, porque o remetente e sorteado);
/// - `gasleft()` calibrado; uma regra por tempo ou por bloco alem do salto testado;
/// - nas redes de `BlockProfile.recognizable`, o contexto: bloco de menos de 1 s (Base, BNB,
///   Arbitrum) e o L1 congelado durante o salto (o L1Block dos rollups OP e o NUMBER da
///   Arbitrum nao andam no bloco simulado), medidos ao vivo em 24/11/2026;
/// - saldo minimo, compra maior que a testada, e pool que nao e o V2 contra o embrulhado.
/// O remetente, o encaminhador, o valor, a fracao vendida, o gas, o saldo, o salto, a gorjeta
/// (entre o p25 e o p75 do `eth_feeHistory` no bloco fixado, mais ruido) e, onde a rede real
/// sorteia, o prevrandao e o beacon root sao sorteados a cada leitura, iguais nas duas fontes.
public enum EVMSellSimulation {
    /// Como os blocos de uma rede se parecem, medido ao vivo em 24/11/2026 nos provedores de
    /// `Endpoints.tradeSimulation`: o intervalo real em 1.000 blocos, o que a rede real
    /// devolve a sonda por `eth_call` e o que o bloco simulado devolve.
    public struct BlockProfile: Sendable, Equatable {
        /// Segundos por bloco simulado: o intervalo real, arredondado, no minimo 1.
        public let blockSeconds: UInt64
        public let randao: Randao
        /// O opcode NUMBER devolve o numero do bloco simulado (na Arbitrum, o da L1).
        public let numberIsBlock: Bool
        public let beaconRoot: BeaconRoot
        public let feeRecipient: FeeRecipient
        /// O contrato consegue reconhecer o bloco simulado nesta rede (o achado
        /// `simulationRecognizable`): bloco real de menos de 1 s, ou o L1 congelado no salto.
        public let recognizable: Bool
        /// Abaixo disto de embrulhado no par, o par e de fachada: `lowLiquidity`.
        public let minimumReserve: BigUInt

        public enum Randao: Sendable, Equatable {
            /// Ethereum: o real e o RANDAO do beacon, novo a cada bloco: sorteado por bloco.
            case drawnPerBlock
            /// Rollups OP: o real e o do bloco do L1 de origem, o mixHash. Igual ao do bloco
            /// fixado nos primeiros 12 s; depois, um sorteado por janela de 12 s.
            case mixHashThenPerEpoch
            /// Arbitrum: o contrato le sempre 1 (DIFFICULTY), mas o mixHash da Nitro carrega a
            /// versao da ArbOS: mandar outro valor desliga o PUSH0, e todo token moderno reverte.
            /// Manda-se o mixHash do bloco fixado.
            case pinnedMixHash
            /// BNB Chain: o contrato le a `difficulty` do bloco (2), nao o mixHash.
            case difficulty
        }

        public enum BeaconRoot: Sendable, Equatable {
            /// Ethereum (EIP-4788): sorteado por bloco.
            case drawnPerBlock
            /// Rollups OP: o do L1 de origem, igual ao do bloco fixado nos primeiros 12 s.
            case pinnedThenPerEpoch
            /// Sem override.
            case none
        }

        public enum FeeRecipient: Sendable, Equatable {
            /// O de toda a rede (o sequenciador): o do bloco fixado.
            case pinned
            /// Ethereum e BNB: um por bloco de verdade. O bloco da compra leva o do fixado; os
            /// seguintes, o de outro bloco real recente.
            case otherRecentBlock
        }
    }

    /// O router V2 de uma rede: a Uniswap V2 (Router02) ou a PancakeSwap V2 na BNB Chain.
    public struct Router: Sendable, Equatable {
        public let chainID: UInt64
        public let router: EVMAddress
        public let factory: EVMAddress
        public let wrappedNative: EVMAddress
        /// A taxa do par: 997/1000 na Uniswap V2, 9975/10000 na PancakeSwap V2.
        public let feeNumerator: UInt64
        public let feeDenominator: UInt64
        public let profile: BlockProfile
    }

    static func address(_ hex: String) -> EVMAddress { EVMAddress(uncheckedBytes: [UInt8](hex: hex)!) }
    public static let ether = BigUInt.power(of: 10, 18)

    static func opStack(_ seconds: UInt64) -> BlockProfile {
        BlockProfile(blockSeconds: seconds, randao: .mixHashThenPerEpoch, numberIsBlock: true, beaconRoot: .pinnedThenPerEpoch,
                     feeRecipient: .pinned, recognizable: true, minimumReserve: ether)
    }

    /// Medidos em 24/11/2026 (intervalo real em 1.000 blocos; sonda por `eth_call` e no bloco
    /// simulado; salto explicito de 200 blocos aceito nos dois provedores, resposta de 325 a
    /// 464 KB, longe do teto de 4 MiB do cliente):
    /// - Ethereum 12,04 s; prevrandao real = mixHash; nada difere no bloco simulado.
    /// - Base 0,20 s, OP 2,00 s, Unichain 1,00 s; o L1Block nao anda em 200 blocos simulados.
    /// - Arbitrum 0,30 s; PREVRANDAO real 1, NUMBER e o da L1 e nao anda.
    /// - BNB 0,45 s; PREVRANDAO real e a `difficulty` (2).
    /// - Polygon fica de fora: o real e 1, e os dois provedores devolvem 0 no bloco simulado,
    ///   mande-se o que for (`noRouterOnNetwork` ate algum provedor respeitar).
    /// Routers conferidos em dois RPCs (codigo igual, `factory()` e `WETH()`). Fontes:
    /// docs.uniswap.org, "V2 Deployment Addresses"; developer.pancake.xyz, "PancakeSwap v2
    /// Addresses". Reserva minima: uns milhares de dolares de embrulhado.
    public static let routers: [UInt64: Router] = [
        1: Router(chainID: 1, router: address("7a250d5630b4cf539739df2c5dacb4c659f2488d"),
                  factory: address("5c69bee701ef814a2b6a3edd4b1652cb9cc5aa6f"), wrappedNative: address("c02aaa39b223fe8d0a0e5c4f27ead9083c756cc2"),
                  feeNumerator: 997, feeDenominator: 1000,
                  profile: BlockProfile(blockSeconds: 12, randao: .drawnPerBlock, numberIsBlock: true, beaconRoot: .drawnPerBlock,
                                        feeRecipient: .otherRecentBlock, recognizable: false, minimumReserve: ether * BigUInt(2))),
        8453: Router(chainID: 8453, router: address("4752ba5dbc23f44d87826276bf6fd6b1c372ad24"),
                     factory: address("8909dc15e40173ff4699343b6eb8132c65e18ec6"), wrappedNative: address("4200000000000000000000000000000000000006"),
                     feeNumerator: 997, feeDenominator: 1000, profile: opStack(1)),
        42161: Router(chainID: 42161, router: address("4752ba5dbc23f44d87826276bf6fd6b1c372ad24"),
                      factory: address("f1d7cc64fb4452f05c498126312ebe29f30fbcf9"), wrappedNative: address("82af49447d8a07e3bd95bd0d56f35241523fbab1"),
                      feeNumerator: 997, feeDenominator: 1000,
                      profile: BlockProfile(blockSeconds: 1, randao: .pinnedMixHash, numberIsBlock: false, beaconRoot: .none,
                                            feeRecipient: .pinned, recognizable: true, minimumReserve: ether)),
        10: Router(chainID: 10, router: address("4a7b5da61326a6379179b40d00f57e5bbdc962c2"),
                   factory: address("0c3c1c532f1e39edf36be9fe0be1410313e074bf"), wrappedNative: address("4200000000000000000000000000000000000006"),
                   feeNumerator: 997, feeDenominator: 1000, profile: opStack(2)),
        56: Router(chainID: 56, router: address("10ed43c718714eb63d5aa57b78b54704e256024e"),
                   factory: address("ca143ce32fe78f1f7019d7d551a6402fc5350c73"), wrappedNative: address("bb4cdb9cbd36b01bd1cbaebf2de08d9173bc095c"),
                   feeNumerator: 9975, feeDenominator: 10_000,
                   profile: BlockProfile(blockSeconds: 1, randao: .difficulty, numberIsBlock: true, beaconRoot: .none,
                                         feeRecipient: .otherRecentBlock, recognizable: true, minimumReserve: ether * BigUInt(3))),
        130: Router(chainID: 130, router: address("284f11109359a7e1306c3e447ef14d38400063ff"),
                    factory: address("1f98400000000000000000000000000000000002"), wrappedNative: address("4200000000000000000000000000000000000006"),
                    feeNumerator: 997, feeDenominator: 1000, profile: opStack(1)),
    ]

    public static func router(on chain: Chain) -> Router? {
        guard chain.family == .evm, let id = chain.evmChainID else { return nil }
        return routers[id]
    }

    // MARK: Funcoes

    static let getPair = try! ABIFunction("getPair(address,address)")  // e6a43905
    static let getReserves = try! ABIFunction("getReserves()")  // 0902f1ac
    static let token0 = try! ABIFunction("token0()")  // 0dfe1681
    static let getAmountsOut = try! ABIFunction("getAmountsOut(uint256,address[])")  // d06ca61f
    static let buyFunction = try! ABIFunction("swapExactETHForTokensSupportingFeeOnTransferTokens(uint256,address[],address,uint256)")  // b6f9de95
    static let sellFunction = try! ABIFunction("swapExactTokensForTokensSupportingFeeOnTransferTokens(uint256,uint256,address[],address,uint256)")  // 5c11d795
    static let pairSwap = try! ABIFunction("swap(uint256,uint256,address,bytes)")  // 022c0d9f
    static let transferFrom = try! ABIFunction("transferFrom(address,address,uint256)")  // 23b872dd

    /// O prazo da troca: o router so compara com o tempo do bloco.
    static let deadline = BigUInt(UInt64.max)

    public static func pairCall(_ router: Router, token: EVMAddress) -> [UInt8] {
        (try? getPair.encodeCall([.address(router.wrappedNative), .address(token)])) ?? []
    }

    public static let reservesCall: [UInt8] = (try? getReserves.encodeCall([])) ?? []
    public static let token0Call: [UInt8] = (try? token0.encodeCall([])) ?? []

    /// O par lido: as duas reservas e quem e o token0.
    public struct Pair: Sendable, Equatable {
        public let address: EVMAddress
        /// O embrulhado e o token0.
        public let wrappedIsToken0: Bool
        public let wrappedReserve: BigUInt
        public let tokenReserve: BigUInt
    }

    /// O par pelas palavras de `getReserves()` e `token0()`.
    public static func pair(_ address: EVMAddress, reserves: [UInt8], token0 word: [UInt8], router: Router) -> Pair? {
        guard reserves.count >= 64, let first = EVMProxySlots.address(inWord: word) else { return nil }
        let r0 = BigUInt(bigEndian: Array(reserves[0..<32])), r1 = BigUInt(bigEndian: Array(reserves[32..<64]))
        let wrappedFirst = first == router.wrappedNative
        return Pair(address: address, wrappedIsToken0: wrappedFirst, wrappedReserve: wrappedFirst ? r0 : r1, tokenReserve: wrappedFirst ? r1 : r0)
    }

    // MARK: Sorteio

    /// O que muda a cada leitura, igual nas duas fontes. Sorteado no modulo de rede com o
    /// gerador do sistema; aqui so os limites.
    public struct Draw: Sendable, Equatable {
        public let sender: EVMAddress
        /// Onde a sonda do cabecalho e posta por `code` override.
        public let probe: EVMAddress
        /// Onde o encaminhador (`forwarderCode`) e posto, e os bytes depois do fim dele.
        public let forwarder: EVMAddress
        public let forwarderTail: [UInt8]
        /// A compra e a reserva do embrulhado dividida por isto (de 0,1% a 1%).
        public let divisor: UInt64
        /// Gas das chamadas fora do teto (as de `Call.atTransactionCap` vao com 2^24).
        public let gas: UInt64
        /// Saldo a mais no remetente, em milesimos do valor da compra.
        public let balanceExtraPerMille: UInt64
        /// Blocos entre o da compra e o da venda.
        public let gap: UInt64
        /// A fracao vendida, em milionesimos do que veio.
        public let soldPerMillion: UInt64
        /// A semente dos prevrandao e beacon roots sorteados (32 bytes).
        public let seed: [UInt8]
        /// Onde a gorjeta cai entre o p25 e o p75, em milionesimos, e o ruido em wei.
        public let tipPosition: UInt64
        public let tipNoise: UInt64
        /// Quantos blocos antes do fixado esta o bloco real cujo minerador assina a venda.
        public let minerOffset: UInt64

        public static let divisors: ClosedRange<UInt64> = 100...1000
        /// Ate 3 milhoes: o pior bloco (o `swap` pelo encaminhador: sonda, `approve`, `transferFrom`
        /// no teto, saldo, `swap` no teto, saldo) soma 2 x 2^24 + 2 x 3 milhoes + uns 50 mil =
        /// 39,6 milhoes, abaixo do menor limite de bloco das redes com router (40 milhoes na Base e
        /// na Optimism, medido em 02/12/2026; Ethereum e Unichain 60, BNB 80, Arbitrum 2^50), mesmo
        /// com o token gastando todo o gas de cada chamada dele sem reverter.
        public static let gasRange: ClosedRange<UInt64> = 1_200_000...3_000_000
        public static let extraRange: ClosedRange<UInt64> = 1...999
        public static let gaps: ClosedRange<UInt64> = 20...200
        public static let soldRange: ClosedRange<UInt64> = 500_001...998_999
        public static let tipNoiseRange: ClosedRange<UInt64> = 0...9_999
        public static let minerOffsets: ClosedRange<UInt64> = 1...64

        public init(
            sender: EVMAddress, probe: EVMAddress, forwarder: EVMAddress, forwarderTail: [UInt8], divisor: UInt64, gas: UInt64,
            balanceExtraPerMille: UInt64, gap: UInt64, soldPerMillion: UInt64, seed: [UInt8], tipPosition: UInt64, tipNoise: UInt64,
            minerOffset: UInt64
        ) {
            func clamp(_ value: UInt64, _ range: ClosedRange<UInt64>) -> UInt64 { min(max(value, range.lowerBound), range.upperBound) }
            self.sender = sender
            self.probe = probe
            self.forwarder = forwarder
            self.forwarderTail = Array(forwarderTail.prefix(32))
            self.divisor = clamp(divisor, Self.divisors)
            self.gas = clamp(gas, Self.gasRange)
            self.balanceExtraPerMille = clamp(balanceExtraPerMille, Self.extraRange)
            self.gap = clamp(gap, Self.gaps)
            // Fracao redonda (multiplo de 1.000 milionesimos) vira a vizinha.
            let sold = clamp(soldPerMillion, Self.soldRange)
            self.soldPerMillion = sold % 1_000 == 0 ? sold + 1 : sold
            self.seed = seed.count == 32 ? seed : Hash.keccak256(seed)
            self.tipPosition = clamp(tipPosition, 0...1_000_000)
            self.tipNoise = clamp(tipNoise, Self.tipNoiseRange)
            self.minerOffset = clamp(minerOffset, Self.minerOffsets)
        }

        /// Endereco que nao serve de remetente nem de contrato injetado: precompilado ou
        /// endereco baixo (19 bytes zero na frente), predeploy dos rollups OP (`0x4200..00xx`)
        /// e os de sistema da Arbitrum (`0xa4b0..`, `0x...0064` a `0x...00ff` ja caem no baixo).
        public static func isReserved(_ address: EVMAddress) -> Bool {
            let bytes = address.bytes
            if bytes.prefix(18).allSatisfy({ $0 == 0 }) { return true }
            if bytes[0] == 0x42, bytes[1..<18].allSatisfy({ $0 == 0 }) { return true }
            if bytes[0] == 0xa4, bytes[1] == 0xb0, bytes[2..<18].allSatisfy({ $0 == 0 }) { return true }
            return false
        }
    }

    // MARK: Cabecalho

    /// O cabecalho do bloco fixado, com as duas fontes de acordo.
    public struct Header: Sendable, Equatable {
        public let number: UInt64
        public let timestamp: UInt64
        public let baseFee: BigUInt
        public let mixHash: [UInt8]
        public let difficulty: BigUInt
        public let miner: EVMAddress
        public let gasLimit: BigUInt
        public let parentBeaconRoot: [UInt8]?

        /// Teto de sanidade: tempo antes de 2^40 s e numero antes de 2^48 (nenhuma soma das
        /// de `overrides` estoura).
        public static let maxTimestamp: UInt64 = 1 << 40
        public static let maxNumber: UInt64 = 1 << 48

        public init(
            number: UInt64, timestamp: UInt64, baseFee: BigUInt, mixHash: [UInt8], difficulty: BigUInt = BigUInt(), miner: EVMAddress,
            gasLimit: BigUInt, parentBeaconRoot: [UInt8]? = nil
        ) {
            self.number = number
            self.timestamp = timestamp
            self.baseFee = baseFee
            self.mixHash = mixHash
            self.difficulty = difficulty
            self.miner = miner
            self.gasLimit = gasLimit
            self.parentBeaconRoot = parentBeaconRoot
        }
    }

    /// O que a sonda le por `eth_call` no bloco fixado: a rede de verdade.
    public struct RealEnvironment: Sendable, Equatable {
        public let prevRandao: BigUInt
        public let coinbase: BigUInt
        public let gasLimit: BigUInt
        public let chainID: BigUInt

        public init(prevRandao: BigUInt, coinbase: BigUInt, gasLimit: BigUInt, chainID: BigUInt) {
            self.prevRandao = prevRandao
            self.coinbase = coinbase
            self.gasLimit = gasLimit
            self.chainID = chainID
        }

        /// As palavras da sonda. Nil: resposta fora do formato.
        public static func from(_ data: [UInt8]) -> RealEnvironment? {
            guard data.count == 256 else { return nil }
            let words = (0..<8).map { BigUInt(bigEndian: Array(data[(32 * $0)..<(32 * $0 + 32)])) }
            return RealEnvironment(prevRandao: words[1], coinbase: words[4], gasLimit: words[5], chainID: words[6])
        }
    }

    /// O `blockOverrides` de um bloco simulado.
    public struct BlockOverrides: Sendable, Equatable {
        public let number: UInt64
        public let time: UInt64
        public let baseFee: BigUInt
        public let feeRecipient: EVMAddress
        public let gasLimit: BigUInt
        public let prevRandao: [UInt8]
        public let beaconRoot: [UInt8]?
    }

    public enum OverrideError: Error, Equatable, Sendable {
        case outOfRange
    }

    /// O bloco `offset` depois do fixado (1: o da compra). `otherMiner`: o minerador de outro
    /// bloco real recente, para os blocos depois do da compra onde a rede tem um por bloco.
    public static func overrides(_ header: Header, router: Router, draw: Draw, offset: UInt64, otherMiner: EVMAddress?) throws -> BlockOverrides {
        let profile = router.profile
        guard header.timestamp < Header.maxTimestamp, header.number < Header.maxNumber, offset >= 1, offset <= Draw.gaps.upperBound + 1 else {
            throw OverrideError.outOfRange
        }
        let (elapsed, overflowA) = offset.multipliedReportingOverflow(by: profile.blockSeconds)
        let (time, overflowB) = header.timestamp.addingReportingOverflow(elapsed)
        let (number, overflowC) = header.number.addingReportingOverflow(offset)
        guard !overflowA, !overflowB, !overflowC else { throw OverrideError.outOfRange }
        let epoch = elapsed / 12
        func drawn(_ tag: UInt8, _ index: UInt64) -> [UInt8] {
            Hash.keccak256(draw.seed + [tag] + BigUInt(index).bigEndianBytes(padTo: 8)!)
        }
        let randao: [UInt8]
        switch profile.randao {
        case .drawnPerBlock: randao = drawn(0x72, offset)
        case .mixHashThenPerEpoch: randao = epoch == 0 ? header.mixHash : drawn(0x72, epoch)
        case .pinnedMixHash: randao = header.mixHash
        case .difficulty: randao = header.difficulty.bigEndianBytes(padTo: 32) ?? header.mixHash
        }
        let beacon: [UInt8]?
        switch profile.beaconRoot {
        case .drawnPerBlock: beacon = drawn(0x62, offset)
        case .pinnedThenPerEpoch: beacon = epoch == 0 ? header.parentBeaconRoot : drawn(0x62, epoch)
        case .none: beacon = nil
        }
        let recipient: EVMAddress
        switch profile.feeRecipient {
        case .pinned: recipient = header.miner
        case .otherRecentBlock: recipient = offset == 1 ? header.miner : (otherMiner ?? header.miner)
        }
        return BlockOverrides(number: number, time: time, baseFee: header.baseFee, feeRecipient: recipient, gasLimit: header.gasLimit,
                              prevRandao: randao, beaconRoot: beacon)
    }

    /// A gorjeta: entre o p25 e o p75 do `eth_feeHistory` no bloco fixado, na posicao
    /// sorteada, mais o ruido.
    /// Rede em que o `eth_feeHistory` da gorjeta zero (Arbitrum): zero, sem ruido. Conferido ao
    /// vivo em 24/11/2026: ali transacoes de verdade pagam so a base fee (gorjeta 0) e o
    /// GASPRICE simulado e a base fee mais a gorjeta, como o `effectiveGasPrice` real.
    public static func tip(p25: BigUInt, p75: BigUInt, draw: Draw) -> BigUInt {
        if p25.isZero, p75.isZero { return BigUInt() }
        let (low, high) = p25 <= p75 ? (p25, p75) : (p75, p25)
        return low + (high - low) * BigUInt(draw.tipPosition) / BigUInt(1_000_000) + BigUInt(draw.tipNoise)
    }

    /// O teto da taxa: o dobro da base fee mais a gorjeta (com base fee zero, a BNB, so a gorjeta).
    public static func maxFee(_ header: Header, tip: BigUInt) -> BigUInt {
        header.baseFee * BigUInt(2) + tip
    }

    /// A sonda do cabecalho, conferida opcode a opcode: oito vezes `op`, `PUSH1 32*i`,
    /// `MSTORE`, com BASEFEE (48), PREVRANDAO (44), TIMESTAMP (42), NUMBER (43), COINBASE (41),
    /// GASLIMIT (45), CHAINID (46) e GASPRICE (3a); depois `PUSH2 0x0100` (tamanho),
    /// `PUSH1 0` (inicio), `RETURN`. Devolve as oito palavras.
    public static let probeCode = [UInt8](hex: "4860005244602052426040524360605241608052" + "4560a0524660c0523a60e052" + "6101006000f3")!

    /// O que a sonda tem de ver num bloco simulado: o cabecalho mandado (base fee, tempo,
    /// numero, quem minera), o preco do gas que a chamada paga (`min(maxFee, baseFee + tip)`;
    /// na BNB, base fee zero, a propria gorjeta) e, no que a rede real decide, o que a sonda le
    /// por `eth_call` no bloco fixado (limite de gas, chainid e, onde o prevrandao nao e
    /// sorteado, ele).
    public static func probeMatches(
        _ result: CallResult, _ overrides: BlockOverrides, real: RealEnvironment, router: Router, buy: Bool, maxFee: BigUInt, tip: BigUInt
    ) -> Bool {
        let data = result.returnData
        guard result.success, data.count == 256 else { return false }
        let words = (0..<8).map { BigUInt(bigEndian: Array(data[(32 * $0)..<(32 * $0 + 32)])) }
        let profile = router.profile
        let expectedRandao: BigUInt
        switch profile.randao {
        case .pinnedMixHash, .difficulty: expectedRandao = real.prevRandao
        case .drawnPerBlock, .mixHashThenPerEpoch: expectedRandao = BigUInt(bigEndian: overrides.prevRandao)
        }
        // O bloco da compra tem de bater com a rede real tambem no prevrandao (onde e o do fixado).
        if buy, profile.randao == .mixHashThenPerEpoch, expectedRandao != real.prevRandao { return false }
        let coinbase = BigUInt(bigEndian: overrides.feeRecipient.bytes)
        guard words[0] == overrides.baseFee, words[1] == expectedRandao, words[2] == BigUInt(overrides.time),
              words[4] == coinbase, words[5] == real.gasLimit, words[6] == real.chainID,
              words[7] == min(maxFee, overrides.baseFee + tip)
        else { return false }
        if buy, coinbase != real.coinbase { return false }
        return !profile.numberIsBlock || words[3] == BigUInt(overrides.number)
    }

    /// O encaminhador, conferido opcode a opcode (o teste trava o digesto do molde):
    /// `36 6000 6000 37` CALLDATACOPY do pedido inteiro para a memoria;
    /// `6000 6000 36 6000 6000 73<token> 5a f1` CALL ao token com o mesmo pedido, sem valor;
    /// `3d 6000 6000 3e` RETURNDATACOPY; `6033 57` JUMPI para 0x33 se o CALL passou;
    /// `3d 6000 fd` REVERT com o retorno; `5b` (0x33) `3d 6000 f3` RETURN com o retorno.
    /// Os bytes sorteados depois do fim mudam o codehash a cada leitura e nunca rodam.
    public static let forwarderPrefix = [UInt8](hex: "366000600037600060003660006000")! + [0x73]
    public static let forwarderSuffix = [UInt8](hex: "5af13d600060003e6033573d6000fd5b3d6000f3")!

    public static func forwarderCode(token: EVMAddress, tail: [UInt8]) -> [UInt8] {
        forwarderPrefix + token.bytes + forwarderSuffix + tail
    }

    // MARK: Chamadas

    /// Uma chamada da simulacao. Toda chamada leva `gas`. `atTransactionCap: true`: a chamada
    /// imita a transacao real do caminho de venda e vai com o teto de uma transacao, 2^24
    /// (`EVMTransaction.maxGasLimit`), o mais que a rede da a ela; senao, `Draw.gas`. A queima
    /// total do gas vira status 0, chamada revertida.
    public struct Call: Sendable, Equatable {
        public let to: EVMAddress
        public let value: BigUInt
        public let data: [UInt8]
        public let atTransactionCap: Bool

        public init(to: EVMAddress, value: BigUInt, data: [UInt8], atTransactionCap: Bool = false) {
            self.to = to
            self.value = value
            self.data = data
            self.atTransactionCap = atTransactionCap
        }

        /// O gas mandado no campo `gas`.
        public func gas(_ draw: Draw) -> UInt64 { atTransactionCap ? EVMTransaction.maxGasLimit : draw.gas }
    }

    /// O que cada chamada devolveu.
    public struct CallResult: Sendable, Equatable {
        public let success: Bool
        public let returnData: [UInt8]

        public init(success: Bool, returnData: [UInt8]) {
            self.success = success
            self.returnData = returnData
        }
    }

    /// Quanto comprar: a reserva do embrulhado dividida pelo divisor sorteado.
    public static func buyValue(_ pair: Pair, draw: Draw) -> BigUInt {
        pair.wrappedReserve / BigUInt(draw.divisor)
    }

    /// O saldo nativo do remetente: o valor da compra, o gas de todas as chamadas (ate 20 com
    /// `Draw.gas` e duas no teto de 2^24 por rodada, cobertas pelas duas vezes o limite do bloco,
    /// que e de 30 milhoes ou mais nas redes com router) com folga, e uma parcela sorteada.
    public static func balance(value: BigUInt, maxFee: BigUInt, header: Header, draw: Draw) -> BigUInt {
        // O limite do bloco com teto: na Arbitrum ele e 2^50 e daria um saldo de ~91 mil ETH.
        value + value * BigUInt(draw.balanceExtraPerMille) / BigUInt(1000)
            + maxFee * (BigUInt(draw.gas) * BigUInt(20) + min(header.gasLimit, maxBlockGas) * BigUInt(2))
    }

    /// O teto do limite de gas do bloco no saldo do remetente.
    public static let maxBlockGas = BigUInt(150_000_000)

    /// A venda: a fracao sorteada do que veio.
    public static func sellAmount(_ received: BigUInt, draw: Draw) -> BigUInt {
        received * BigUInt(draw.soldPerMillion) / BigUInt(1_000_000)
    }

    /// Bloco da compra: sonda, o que viria, a compra, o que veio.
    public static func buyBlock(_ router: Router, token: EVMAddress, draw: Draw, value: BigUInt) throws -> [Call] {
        let path: ABIValue = .array([.address(router.wrappedNative), .address(token)])
        return [
            Call(to: draw.probe, value: 0, data: []),
            Call(to: router.router, value: 0, data: try getAmountsOut.encodeCall([.uint(value), path])),
            Call(to: router.router, value: value, data: try buyFunction.encodeCall([.uint(0), path, .address(draw.sender), .uint(deadline)])),
            Call(to: token, value: 0, data: ERC20.balanceOf(owner: draw.sender)),
        ]
    }

    /// O bloco antes da venda pelo router (o ultimo do salto): aprovar (no teto de gas), o que
    /// voltaria, o saldo do embrulhado. Como uma carteira de verdade, que aprova numa transacao e
    /// vende em outra, num bloco seguinte.
    public static func preSaleBlock(_ router: Router, token: EVMAddress, draw: Draw, amount: BigUInt) throws -> [Call] {
        let path: ABIValue = .array([.address(token), .address(router.wrappedNative)])
        return [
            Call(to: token, value: 0, data: ERC20.approve(spender: router.router, amount: amount), atTransactionCap: true),
            Call(to: router.router, value: 0, data: try getAmountsOut.encodeCall([.uint(amount), path])),
            Call(to: router.wrappedNative, value: 0, data: ERC20.balanceOf(owner: draw.sender)),
        ]
    }

    /// O bloco da venda pelo router: a venda (no teto de gas de uma transacao, primeira do bloco),
    /// a sonda (`saleProbeIndex`) e o saldo do embrulhado de novo.
    public static func saleBlock(_ router: Router, token: EVMAddress, draw: Draw, amount: BigUInt) throws -> [Call] {
        let path: ABIValue = .array([.address(token), .address(router.wrappedNative)])
        return [
            Call(to: router.router, value: 0, data: try sellFunction.encodeCall([.uint(amount), .uint(0), path, .address(draw.sender), .uint(deadline)]),
                 atTransactionCap: true),
            Call(to: draw.probe, value: 0, data: []),
            Call(to: router.wrappedNative, value: 0, data: ERC20.balanceOf(owner: draw.sender)),
        ]
    }

    /// Onde fica a sonda no bloco da venda pelo router.
    public static let saleProbeIndex = 1

    /// A rota que leva o token ao par sem o router.
    public enum Route: Sendable, Equatable {
        /// O remetente faz `transfer` ao par.
        case direct
        /// O encaminhador faz `transferFrom(remetente, par, valor)`, depois de aprovado.
        case forwarder
    }

    /// As chamadas que levam o token ao par por `route`: o `approve` do encaminhador e o
    /// envio, ou so o `transfer`. O envio vai no teto de gas de uma transacao, como a venda pelo
    /// router: com um gas sorteado e menor, o token que barra a venda direta por `gasleft()`
    /// passava so na simulacao, e a rota ficava "passou" no lugar de `sellOnlyThroughRouter`.
    static func delivery(_ route: Route, token: EVMAddress, pair: Pair, draw: Draw, amount: BigUInt) throws -> [Call] {
        switch route {
        case .direct:
            return [Call(to: token, value: 0, data: ERC20.transfer(to: pair.address, amount: amount), atTransactionCap: true)]
        case .forwarder:
            // O `approve` ao encaminhador leva o gas sorteado: o token que barra `approve` por gas ja
            // reverte o `approve` do router, que vai no teto, e a venda fica barrada por ali.
            return [
                Call(to: token, value: 0, data: ERC20.approve(spender: draw.forwarder, amount: amount)),
                Call(to: draw.forwarder, value: 0, data: try transferFrom.encodeCall([.address(draw.sender), .address(pair.address), .uint(amount)]),
                     atTransactionCap: true),
            ]
        }
    }

    /// Primeira parte: sonda, a entrega ao par, o saldo do token no par e as reservas.
    public static func deliveryBlock(_ route: Route, token: EVMAddress, pair: Pair, draw: Draw, amount: BigUInt) throws -> [Call] {
        [Call(to: draw.probe, value: 0, data: [])] + (try delivery(route, token: token, pair: pair, draw: draw, amount: amount)) + [
            Call(to: token, value: 0, data: ERC20.balanceOf(owner: pair.address)),
            Call(to: pair.address, value: 0, data: reservesCall),
        ]
    }

    /// A venda inteira pela rota: sonda, a entrega, o saldo do embrulhado, o `swap` no par, o
    /// saldo de novo.
    public static func swapBlock(_ route: Route, router: Router, token: EVMAddress, pair: Pair, draw: Draw, amount: BigUInt, out: BigUInt) throws -> [Call] {
        let outs: [ABIValue] = pair.wrappedIsToken0 ? [.uint(out), .uint(0)] : [.uint(0), .uint(out)]
        return [Call(to: draw.probe, value: 0, data: [])] + (try delivery(route, token: token, pair: pair, draw: draw, amount: amount)) + [
            Call(to: router.wrappedNative, value: 0, data: ERC20.balanceOf(owner: draw.sender)),
            Call(to: pair.address, value: 0, data: try pairSwap.encodeCall(outs + [.address(draw.sender), .bytes([])]), atTransactionCap: true),
            Call(to: router.wrappedNative, value: 0, data: ERC20.balanceOf(owner: draw.sender)),
        ]
    }

    static func deliveryCount(_ route: Route) -> Int { route == .direct ? 1 : 2 }

    // MARK: Leitura dos retornos

    /// O que a compra deu.
    public enum Bought: Sendable, Equatable {
        case reverted
        case noQuote
        case tooSmall
        /// A compra passou e `balanceOf` reverteu ou veio curto: e o token, nao a rede.
        case unreadable
        case malformed
        case received(amount: BigUInt, expected: BigUInt)
    }

    /// Menos que isto na cotacao (unidades do token ou wei do embrulhado): o arredondamento
    /// da conta da taxa pesa demais.
    public static let minimumQuote = BigUInt(1_000_000)

    /// Os retornos do bloco da compra, sem a sonda (conferida antes).
    public static func bought(_ results: [CallResult]) -> Bought {
        guard results.count == 4 else { return .malformed }
        guard results[1].success, let expected = lastAmount(results[1].returnData) else { return .noQuote }
        guard expected >= minimumQuote else { return .tooSmall }
        guard results[2].success else { return .reverted }
        guard results[3].success, results[3].returnData.count >= 32 else { return .unreadable }
        return .received(amount: BigUInt(bigEndian: Array(results[3].returnData.prefix(32))), expected: expected)
    }

    /// A venda pelo router: a taxa e o que voltaria, ou o que deu errado.
    public enum Sold: Sendable, Equatable {
        case taxBps(Int, expectedOut: BigUInt)
        case reverted
        case tooSmall
        case malformed
    }

    /// Os retornos na ordem de sempre: sonda, `approve`, `getAmountsOut`, saldo antes, venda,
    /// saldo depois.
    public static func sold(_ results: [CallResult]) -> Sold {
        guard results.count == 6 else { return .malformed }
        guard results[1].success, results[4].success else { return .reverted }
        guard results[2].success, let expectedOut = lastAmount(results[2].returnData),
              results[3].success, results[3].returnData.count >= 32, results[5].success, results[5].returnData.count >= 32
        else { return .malformed }
        guard expectedOut >= minimumQuote else { return .tooSmall }
        let before = BigUInt(bigEndian: Array(results[3].returnData.prefix(32)))
        let after = BigUInt(bigEndian: Array(results[5].returnData.prefix(32)))
        return .taxBps(taxBps(expected: expectedOut, actual: after > before ? after - before : BigUInt()), expectedOut: expectedOut)
    }

    /// Os retornos dos dois blocos da venda pelo router (`preSaleBlock` e `saleBlock`), na ordem
    /// de `sold(_:)`. Bloco com outra contagem: `.malformed`.
    public static func sold(pre: [CallResult], sale: [CallResult]) -> Sold {
        guard pre.count == 3, sale.count == 3 else { return .malformed }
        return sold([sale[saleProbeIndex], pre[0], pre[1], pre[2], sale[0], sale[2]])
    }

    /// Primeira parte da rota: quanto sair do par pelo que chegou, e a taxa da rota (o que se
    /// perdeu entre o que saiu do remetente e o que chegou ao par; o `swap` no par e conta fixa).
    public enum Delivered: Sendable, Equatable {
        case out(BigUInt, taxBps: Int)
        /// A entrega reverteu, ou passou sem chegar nada ao par: a venda por esta rota e impossivel.
        case impossible
        case unreadable
    }

    public static func delivered(_ results: [CallResult], route: Route, pair: Pair, router: Router, amount: BigUInt) -> Delivered {
        let n = deliveryCount(route)
        guard results.count == 3 + n else { return .unreadable }
        guard results[1..<(1 + n)].allSatisfy(\.success) else { return .impossible }
        let balanceResult = results[1 + n], reservesResult = results[2 + n]
        // O saldo do par e o token que responde: se ele reverte ou vem curto so para quem nao e o
        // router, a venda por esta rota fica barrada, nao "nao conferida" (o token trocaria
        // `sellOnlyThroughRouter`, alto, por `directSaleUntested`, cautela; 01/12/2026).
        guard balanceResult.success, balanceResult.returnData.count >= 32 else { return .impossible }
        guard reservesResult.success, reservesResult.returnData.count >= 64 else { return .unreadable }
        let balance = BigUInt(bigEndian: Array(balanceResult.returnData.prefix(32)))
        let r0 = BigUInt(bigEndian: Array(reservesResult.returnData[0..<32])), r1 = BigUInt(bigEndian: Array(reservesResult.returnData[32..<64]))
        let (reserveIn, reserveOut) = pair.wrappedIsToken0 ? (r1, r0) : (r0, r1)
        guard balance > reserveIn else { return .impossible }
        let arrived = balance - reserveIn
        let inWithFee = arrived * BigUInt(router.feeNumerator)
        let out = inWithFee * reserveOut / (reserveIn * BigUInt(router.feeDenominator) + inWithFee)
        // Um milesimo a menos: o par aceita receber a mais, nunca dar a mais.
        let safe = out * BigUInt(999) / BigUInt(1000)
        return safe.isZero ? .impossible : .out(safe, taxBps: taxBps(expected: amount, actual: arrived))
    }

    /// A venda inteira pela rota: o embrulhado que voltou, ou nil se reverteu. `unreadable`:
    /// a resposta nao fecha.
    public enum Swapped: Sendable, Equatable {
        case got(BigUInt)
        case reverted
        case unreadable
    }

    public static func swapped(_ results: [CallResult], route: Route) -> Swapped {
        let n = deliveryCount(route)
        guard results.count == 4 + n else { return .unreadable }
        guard results[1..<(1 + n)].allSatisfy(\.success), results[2 + n].success else { return .reverted }
        let before = results[1 + n], after = results[3 + n]
        guard before.success, after.success, before.returnData.count >= 32, after.returnData.count >= 32 else { return .unreadable }
        let b = BigUInt(bigEndian: Array(before.returnData.prefix(32))), a = BigUInt(bigEndian: Array(after.returnData.prefix(32)))
        return .got(a > b ? a - b : BigUInt())
    }

    /// 1 - actual / expected em pontos-base, de 0 a 10000. Veio mais que o esperado: zero.
    public static func taxBps(expected: BigUInt, actual: BigUInt) -> Int {
        guard !expected.isZero else { return 10_000 }
        guard actual < expected else { return 0 }
        let lost = (expected - actual) * BigUInt(10_000) / expected
        return Int(lost.uint64 ?? 10_000)
    }

    /// A perda de ida e volta, em pontos-base. Venda nao medida conta zero (a compra decide).
    public static func roundTripBps(buy: Int, sell: Int?) -> Int {
        let kept = (10_000 - min(max(buy, 0), 10_000)) * (10_000 - min(max(sell ?? 0, 0), 10_000))
        return 10_000 - kept / 10_000
    }

    /// O ultimo valor de `uint256[]` (o retorno de `getAmountsOut` com dois passos).
    static func lastAmount(_ data: [UInt8]) -> BigUInt? {
        guard data.count == 128, BigUInt(bigEndian: Array(data[0..<32])) == BigUInt(32),
              BigUInt(bigEndian: Array(data[32..<64])) == BigUInt(2)
        else { return nil }
        return BigUInt(bigEndian: Array(data[96..<128]))
    }
}

/// Uma venda que passou no teste, com o que a tela precisa para dizer o limite dela.
public struct EVMSaleTest: Sendable, Equatable {
    public let buyTaxBps: Int
    /// A pior taxa de venda das rotas medidas. Nil: nao deu para medir a venda (a compra
    /// levou quase tudo), e a compra decide.
    public let sellTaxBps: Int?
    public let routerSellTaxBps: Int?
    public let directSellTaxBps: Int?
    public let forwarderSellTaxBps: Int?
    /// A venda direta ao par e a venda por outro contrato.
    public let direct: EVMSellOutcome.RouteSale
    public let forwarder: EVMSellOutcome.RouteSale
    /// O bloco fixado.
    public let block: UInt64
    /// O valor comprado no teste, em wei da moeda nativa.
    public let testedValue: BigUInt
    /// A fracao vendida, em milionesimos do que veio.
    public let soldPerMillion: UInt64
    /// Segundos simulados entre a compra e a venda.
    public let secondsBetween: UInt64
    /// Nesta rede o contrato consegue reconhecer o teste (`BlockProfile.recognizable`).
    public let recognizable: Bool

    public init(
        buyTaxBps: Int, routerSellTaxBps: Int?, directSellTaxBps: Int? = nil, forwarderSellTaxBps: Int? = nil,
        direct: EVMSellOutcome.RouteSale = .passed, forwarder: EVMSellOutcome.RouteSale = .passed, block: UInt64,
        testedValue: BigUInt = BigUInt(), soldPerMillion: UInt64 = 0, secondsBetween: UInt64 = 0, recognizable: Bool = false
    ) {
        self.buyTaxBps = buyTaxBps
        self.routerSellTaxBps = routerSellTaxBps
        self.directSellTaxBps = directSellTaxBps
        self.forwarderSellTaxBps = forwarderSellTaxBps
        self.sellTaxBps = [routerSellTaxBps, directSellTaxBps, forwarderSellTaxBps].compactMap { $0 }.max()
        self.direct = direct
        self.forwarder = forwarder
        self.block = block
        self.testedValue = testedValue
        self.soldPerMillion = soldPerMillion
        self.secondsBetween = secondsBetween
        self.recognizable = recognizable
    }

    public var roundTripBps: Int { EVMSellSimulation.roundTripBps(buy: buyTaxBps, sell: sellTaxBps) }
}

/// O que a simulacao de compra e venda deu.
public enum EVMSellOutcome: Sendable, Equatable {
    /// Comprou e vendeu pelo router. Nunca quer dizer "pode vender".
    case sold(EVMSaleTest)
    /// A compra reverteu.
    case buyReverted
    /// A compra passou e o `balanceOf` do token reverteu ou veio curto, com as fontes de
    /// acordo e o cabecalho conferido: e o token.
    case tokenReadBroken
    /// A venda pelo router reverteu, e uma de 10% do comprado, no salto maximo, passou. O teste
    /// e o da venda pequena e tardia, com as taxas medidas nela.
    case sellLimitedInTest(EVMSaleTest)
    /// Comprou, e a venda (ou o `approve` dela) reverteu, tambem a pequena: o golpe "compra
    /// mas nao vende".
    case sellReverted
    /// Nao deu para simular. Nunca quer dizer que esta tudo bem.
    case unavailable(EVMSellUnavailable)

    /// Uma rota de venda sem o router.
    public enum RouteSale: Sendable, Equatable {
        case passed
        /// O router vendeu e esta rota reverteu, ou a entrega nao chegou ao par.
        case reverted
        /// Nao deu para conferir.
        case notChecked
    }
}

public enum EVMSellUnavailable: String, Sendable, Equatable, Codable {
    /// A rede nao tem router V2 conferido, ou os provedores nao simulam o bloco dela direito.
    case noRouterOnNetwork
    /// Nesta rede a venda nao e testada (Solana, e as outras familias).
    case notTestedOnNetwork
    /// Nenhum par V2 contra o embrulhado, ou o router nao cota.
    case noKnownPool
    /// O par tem pouco embrulhado: pode ser de fachada.
    case lowLiquidity
    /// A cotacao e pequena demais para a conta da taxa.
    case amountTooSmall
    /// A rede nao tem dois provedores com `eth_simulateV1`, ou o bloco simulado nao bateu com
    /// a rede real (a sonda viu outra coisa).
    case providerUnsupported
    /// As duas fontes responderam diferente.
    case providersDisagree
    /// Tempo esgotado.
    case timedOut
    /// Resposta fora do formato, ou a rede caiu no meio.
    case readFailed
    /// A compra passou, com as fontes de acordo, e a rodada da venda quebrou de um jeito que so o
    /// token consegue provocar: a chamada depois da venda estourou o gas do bloco (-38015) ou o
    /// teto do provedor (-38013), erro de execucao, resposta grande demais, os retornos da venda
    /// fora do formato, ou a cotacao da volta despencou com taxa de compra baixa (o par mexido
    /// entre a compra e a venda). Pesa como venda que reverte (`ContractRisk` devolve
    /// `sellReverted`), nunca como "nao testada" (achado A1, 01/12/2026).
    case saleRoundBroke
    /// A leitura nao rodou a simulacao (token fora da lista sem simulacao e achado, nunca silencio).
    case notRun
}
