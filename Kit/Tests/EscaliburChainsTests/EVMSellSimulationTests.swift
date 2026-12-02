import EscaliburCore
import Foundation
import Testing
@testable import EscaliburChains

/// A simulacao de compra e venda, na parte pura: o router e o perfil de bloco de cada rede,
/// o cabecalho simulado contra a rede real, a sonda, o encaminhador, a calldata, a leitura
/// dos retornos e o veredito. A busca tem os testes dela em `EVMSellSimulatorTests`.
@Suite("Simulacao de compra e venda: cabecalho, rotas, retornos e veredito")
struct EVMSellSimulationTests {
    typealias S = EVMSellSimulation
    static let token = SyntheticBytecode.address(0x71)
    static let router = S.routers[1]!
    static let draw = S.Draw(
        sender: SyntheticBytecode.address(0x72), probe: SyntheticBytecode.address(0x73), forwarder: SyntheticBytecode.address(0x76),
        forwarderTail: [0xde, 0xad], divisor: 500, gas: 2_000_000, balanceExtraPerMille: 123, gap: 40, soldPerMillion: 777_777,
        seed: [UInt8](repeating: 0x5e, count: 32), tipPosition: 500_000, tipNoise: 7, minerOffset: 3
    )
    static let header = S.Header(
        number: 1_000, timestamp: 1_700_000_000, baseFee: BigUInt(400_000_000), mixHash: [UInt8](repeating: 0x11, count: 32),
        difficulty: BigUInt(2), miner: SyntheticBytecode.address(0x74), gasLimit: BigUInt(36_000_000), parentBeaconRoot: [UInt8](repeating: 0xbe, count: 32)
    )
    static let pair = S.Pair(address: SyntheticBytecode.address(0x75), wrappedIsToken0: true,
                             wrappedReserve: BigUInt(10) * BigUInt.power(of: 10, 18), tokenReserve: BigUInt.power(of: 10, 24))

    static func word(_ value: BigUInt) -> [UInt8] { value.bigEndianBytes(padTo: 32)! }
    static func amounts(_ last: BigUInt) -> [UInt8] { word(32) + word(2) + word(1) + word(last) }
    static func ok(_ data: [UInt8] = []) -> S.CallResult { .init(success: true, returnData: data) }
    static let failed = S.CallResult(success: false, returnData: [])
    static let probe = ok([UInt8](repeating: 0, count: 256))

    /// O que a sonda devolveria num bloco simulado: os campos mandados, e o resto como dado.
    /// Com gorjeta 0 e teto folgado, o GASPRICE visto e a base fee.
    static func probeAnswer(_ o: S.BlockOverrides, randao: [UInt8]? = nil, gasLimit: BigUInt = BigUInt(36_000_000), chainID: BigUInt = 1,
                            gasPrice: BigUInt? = nil) -> S.CallResult {
        ok(word(o.baseFee) + (randao ?? o.prevRandao) + word(BigUInt(o.time)) + word(BigUInt(o.number)) + word(BigUInt(bigEndian: o.feeRecipient.bytes))
           + word(gasLimit) + word(chainID) + word(gasPrice ?? o.baseFee))
    }

    static let maxFee = BigUInt.power(of: 10, 18)

    static func real(randao: [UInt8]) -> S.RealEnvironment {
        S.RealEnvironment(prevRandao: BigUInt(bigEndian: randao), coinbase: BigUInt(bigEndian: header.miner.bytes), gasLimit: BigUInt(36_000_000), chainID: 1)
    }

    @Test("Os seletores das chamadas sao o keccak das assinaturas; o caminho de venda do token vai no teto de gas de uma transacao; o pior bloco cabe")
    func selectors() throws {
        for (data, text) in [
            (S.pairCall(Self.router, token: Self.token), "getPair(address,address)"),
            (S.reservesCall, "getReserves()"), (S.token0Call, "token0()"),
        ] {
            #expect(Array(data.prefix(4)) == Array(Hash.keccak256(Array(text.utf8)).prefix(4)), "\(text)")
        }
        let buy = try S.buyBlock(Self.router, token: Self.token, draw: Self.draw, value: 1_000)
        let pre = try S.preSaleBlock(Self.router, token: Self.token, draw: Self.draw, amount: 2_000)
        let sale = try S.saleBlock(Self.router, token: Self.token, draw: Self.draw, amount: 2_000)
        let directSwap = try S.swapBlock(.direct, router: Self.router, token: Self.token, pair: Self.pair, draw: Self.draw, amount: 2_000, out: 9)
        let direct = try S.deliveryBlock(.direct, token: Self.token, pair: Self.pair, draw: Self.draw, amount: 2_000)
        let forward = try S.deliveryBlock(.forwarder, token: Self.token, pair: Self.pair, draw: Self.draw, amount: 2_000)
        let swap = try S.swapBlock(.forwarder, router: Self.router, token: Self.token, pair: Self.pair, draw: Self.draw, amount: 2_000, out: 9)
        let expected: [(S.Call, String)] = [
            (buy[1], "getAmountsOut(uint256,address[])"),
            (buy[2], "swapExactETHForTokensSupportingFeeOnTransferTokens(uint256,address[],address,uint256)"),
            (buy[3], "balanceOf(address)"),
            (pre[0], "approve(address,uint256)"), (pre[1], "getAmountsOut(uint256,address[])"), (pre[2], "balanceOf(address)"),
            (sale[0], "swapExactTokensForTokensSupportingFeeOnTransferTokens(uint256,uint256,address[],address,uint256)"),
            (sale[2], "balanceOf(address)"),
            (direct[1], "transfer(address,uint256)"), (direct[2], "balanceOf(address)"), (direct[3], "getReserves()"),
            (forward[1], "approve(address,uint256)"), (forward[2], "transferFrom(address,address,uint256)"),
            (swap[4], "swap(uint256,uint256,address,bytes)"),
        ]
        for (call, text) in expected {
            #expect(Array(call.data.prefix(4)) == Array(Hash.keccak256(Array(text.utf8)).prefix(4)), "\(text)")
        }
        for block in [buy, direct, forward, swap] { #expect(block[0] == S.Call(to: Self.draw.probe, value: 0, data: [])) }
        // A venda pelo router e a primeira do bloco dela, a sonda logo depois.
        #expect(sale[S.saleProbeIndex] == S.Call(to: Self.draw.probe, value: 0, data: []) && S.saleProbeIndex == 1)
        // No teto de gas de uma transacao (2^24): o `approve` e a venda pelo router, a entrega e o `swap` das rotas (o `approve`
        // ao encaminhador leva o sorteado).
        #expect(pre.map(\.atTransactionCap) == [true, false, false])
        #expect(sale.map(\.atTransactionCap) == [true, false, false])
        #expect(direct.map(\.atTransactionCap) == [false, true, false, false])
        #expect(forward.map(\.atTransactionCap) == [false, false, true, false, false])
        #expect(directSwap.map(\.atTransactionCap) == [false, true, false, true, false])
        #expect(swap.map(\.atTransactionCap) == [false, false, true, false, true, false])
        #expect(buy.allSatisfy { !$0.atTransactionCap })
        // Toda chamada leva `gas`: o teto de uma transacao (nunca mais que uma transacao de verdade recebe), ou o sorteado.
        #expect(EVMTransaction.maxGasLimit == 16_777_216)
        for block in [buy, pre, sale, direct, forward, directSwap, swap] {
            for call in block {
                #expect(call.gas(Self.draw) == (call.atTransactionCap ? EVMTransaction.maxGasLimit : Self.draw.gas))
                #expect(call.gas(Self.draw) <= EVMTransaction.maxGasLimit)
            }
        }
        // Pior caso por bloco, no menor limite de bloco das redes com router (40 milhoes, Base e Optimism, 02/12/2026), com o gas
        // sorteado no maximo: antes de cada chamada, o provedor confere o gas ja usado no bloco mais o pedido dela. Toda chamada
        // conta o pedido inteiro como usado, fora a sonda e o saldo do embrulhado (codigo fixo, menos de 50 mil).
        let blockFloor: UInt64 = 40_000_000
        let top = S.Draw(sender: Self.draw.sender, probe: Self.draw.probe, forwarder: Self.draw.forwarder, forwarderTail: [1], divisor: 500,
                         gas: S.Draw.gasRange.upperBound, balanceExtraPerMille: 1, gap: 40, soldPerMillion: 777_777, seed: [], tipPosition: 0,
                         tipNoise: 0, minerOffset: 1)
        var worst: UInt64 = 0
        for block in [
            try S.buyBlock(Self.router, token: Self.token, draw: top, value: 1_000),
            try S.preSaleBlock(Self.router, token: Self.token, draw: top, amount: 2_000),
            try S.saleBlock(Self.router, token: Self.token, draw: top, amount: 2_000),
            try S.deliveryBlock(.direct, token: Self.token, pair: Self.pair, draw: top, amount: 2_000),
            try S.deliveryBlock(.forwarder, token: Self.token, pair: Self.pair, draw: top, amount: 2_000),
            try S.swapBlock(.direct, router: Self.router, token: Self.token, pair: Self.pair, draw: top, amount: 2_000, out: 9),
            try S.swapBlock(.forwarder, router: Self.router, token: Self.token, pair: Self.pair, draw: top, amount: 2_000, out: 9),
        ] {
            var used: UInt64 = 0
            for call in block {
                worst = max(worst, used + call.gas(top))
                #expect(used + call.gas(top) <= blockFloor)
                used += call.to == top.probe || call.to == Self.router.wrappedNative ? 50_000 : call.gas(top)
            }
        }
        // O `swap` pelo encaminhador: 2 x 2^24 + 2 x 3 milhoes + 2 x 50 mil.
        #expect(worst == 2 * EVMTransaction.maxGasLimit + 2 * S.Draw.gasRange.upperBound + 100_000)
        #expect(forward[1].data == ERC20.approve(spender: Self.draw.forwarder, amount: 2_000) && forward[2].to == Self.draw.forwarder)
        #expect(swap[4].data == (try S.pairSwap.encodeCall([.uint(9), .uint(0), .address(Self.draw.sender), .bytes([])])))
    }

    @Test("Sonda: oito leituras do bloco, conferidas opcode a opcode")
    func probeCode() {
        #expect(S.probeCode == [
            0x48, 0x60, 0x00, 0x52, 0x44, 0x60, 0x20, 0x52, 0x42, 0x60, 0x40, 0x52, 0x43, 0x60, 0x60, 0x52,  // BASEFEE PREVRANDAO TIMESTAMP NUMBER
            0x41, 0x60, 0x80, 0x52, 0x45, 0x60, 0xa0, 0x52, 0x46, 0x60, 0xc0, 0x52, 0x3a, 0x60, 0xe0, 0x52,  // COINBASE GASLIMIT CHAINID GASPRICE
            0x61, 0x01, 0x00, 0x60, 0x00, 0xf3,  // PUSH2 256, PUSH1 0, RETURN
        ])
        #expect(S.RealEnvironment.from([UInt8](repeating: 0, count: 255)) == nil)
    }

    @Test("Encaminhador: o molde travado por digesto, o salto para o JUMPDEST 0x33 e o rabo sorteado")
    func forwarder() {
        let code = S.forwarderCode(token: Self.token, tail: [0x01, 0x02])
        #expect(code.count == 56 + 2 && code[0x33] == 0x5b)
        #expect(Array(code[15...35]) == [0x73] + Self.token.bytes)
        // O destino do JUMPI e o JUMPDEST: `60 33 57` em 44..46.
        #expect(Array(code[44...46]) == [0x60, 0x33, 0x57])
        #expect(Hash.keccak256(S.forwarderPrefix + S.forwarderSuffix).prefix(4) == Hash.keccak256([UInt8](hex: "366000600037600060003660006000735af13d600060003e6033573d6000fd5b3d6000f3")!).prefix(4))
        #expect(Hex.encode(Hash.keccak256(S.forwarderPrefix + S.forwarderSuffix)) == Hex.encode(Hash.keccak256([UInt8](hex: "366000600037600060003660006000735af13d600060003e6033573d6000fd5b3d6000f3")!)))
        // A leitura do bytecode ve o CALL e nada de DELEGATECALL; o rabo depois do RETURN nao roda.
        let scan = EVMBytecodeScan.scan(S.forwarderCode(token: Self.token, tail: [0xff, 0xf4]))
        #expect(!scan.hasSelfDestruct && !scan.hasDelegateCall)
    }

    @Test("Cabecalho por rede: Ethereum sorteia prevrandao e beacon root por bloco; OP usa o do L1 nos primeiros 12 s")
    func overrides() throws {
        let buy = try S.overrides(Self.header, router: Self.router, draw: Self.draw, offset: 1, otherMiner: SyntheticBytecode.address(0x77))
        let sell = try S.overrides(Self.header, router: Self.router, draw: Self.draw, offset: 41, otherMiner: SyntheticBytecode.address(0x77))
        #expect(buy.number == 1_001 && buy.time == 1_700_000_012 && buy.feeRecipient == Self.header.miner && buy.gasLimit == Self.header.gasLimit)
        #expect(sell.number == 1_041 && sell.time == 1_700_000_000 + 41 * 12 && sell.feeRecipient == SyntheticBytecode.address(0x77))
        #expect(buy.prevRandao != sell.prevRandao && buy.prevRandao != Self.header.mixHash && buy.beaconRoot != nil && buy.beaconRoot != sell.beaconRoot)
        let base = S.routers[8453]!
        let early = try S.overrides(Self.header, router: base, draw: Self.draw, offset: 11, otherMiner: nil)
        let later = try S.overrides(Self.header, router: base, draw: Self.draw, offset: 12, otherMiner: nil)
        #expect(early.prevRandao == Self.header.mixHash && early.beaconRoot == Self.header.parentBeaconRoot)
        #expect(later.prevRandao != Self.header.mixHash && later.beaconRoot != Self.header.parentBeaconRoot && later.feeRecipient == Self.header.miner)
        // Arbitrum manda o mixHash (o PUSH0 depende dele); BNB, a difficulty.
        let arbitrum = try S.overrides(Self.header, router: S.routers[42161]!, draw: Self.draw, offset: 41, otherMiner: nil)
        #expect(arbitrum.prevRandao == Self.header.mixHash && arbitrum.beaconRoot == nil && arbitrum.time == 1_700_000_041)
        let bnb = try S.overrides(Self.header, router: S.routers[56]!, draw: Self.draw, offset: 41, otherMiner: SyntheticBytecode.address(0x77))
        #expect(bnb.prevRandao == Self.word(2) && bnb.feeRecipient == SyntheticBytecode.address(0x77))
        // Polygon fora: os provedores devolvem 0 no PREVRANDAO.
        #expect(S.router(on: .polygon) == nil)
        // Teto de sanidade.
        let wild = S.Header(number: S.Header.maxNumber, timestamp: 1, baseFee: 0, mixHash: Self.header.mixHash, miner: Self.header.miner, gasLimit: 1)
        #expect(throws: S.OverrideError.outOfRange) { try S.overrides(wild, router: Self.router, draw: Self.draw, offset: 1, otherMiner: nil) }
        #expect(throws: S.OverrideError.outOfRange) { try S.overrides(Self.header, router: Self.router, draw: Self.draw, offset: 500, otherMiner: nil) }
    }

    @Test("Sonda contra a rede real: coinbase, limite e chainid do real; prevrandao do real onde nao e sorteado")
    func probeMatches() throws {
        let buy = try S.overrides(Self.header, router: Self.router, draw: Self.draw, offset: 1, otherMiner: nil)
        let real = Self.real(randao: Self.header.mixHash)
        #expect(S.probeMatches(Self.probeAnswer(buy), buy, real: real, router: Self.router, buy: true, maxFee: Self.maxFee, tip: 0))
        // O provedor que ignora o cabecalho (base fee zero) e pego; limite ou chainid diferentes do real tambem.
        let zero = S.BlockOverrides(number: buy.number, time: buy.time, baseFee: 0, feeRecipient: buy.feeRecipient, gasLimit: buy.gasLimit, prevRandao: buy.prevRandao, beaconRoot: nil)
        #expect(!S.probeMatches(Self.probeAnswer(zero), buy, real: real, router: Self.router, buy: true, maxFee: Self.maxFee, tip: 0))
        #expect(!S.probeMatches(Self.probeAnswer(buy, gasLimit: 1), buy, real: real, router: Self.router, buy: true, maxFee: Self.maxFee, tip: 0))
        #expect(!S.probeMatches(Self.probeAnswer(buy, chainID: 2), buy, real: real, router: Self.router, buy: true, maxFee: Self.maxFee, tip: 0))
        // GASPRICE: min(maxFee, baseFee + tip). Outro preco, o provedor nao cobrou o que mandamos.
        #expect(S.probeMatches(Self.probeAnswer(buy, gasPrice: buy.baseFee + 7), buy, real: real, router: Self.router, buy: true, maxFee: Self.maxFee, tip: 7))
        #expect(S.probeMatches(Self.probeAnswer(buy, gasPrice: 5), buy, real: real, router: Self.router, buy: true, maxFee: 5, tip: 7))
        #expect(!S.probeMatches(Self.probeAnswer(buy, gasPrice: 1), buy, real: real, router: Self.router, buy: true, maxFee: Self.maxFee, tip: 7))
        // Arbitrum: manda o mixHash, o contrato le 1, como na rede real.
        let arbitrum = S.routers[42161]!
        let one = [UInt8](repeating: 0, count: 31) + [1]
        let arb = try S.overrides(Self.header, router: arbitrum, draw: Self.draw, offset: 1, otherMiner: nil)
        let arbReal = S.RealEnvironment(prevRandao: 1, coinbase: BigUInt(bigEndian: Self.header.miner.bytes), gasLimit: BigUInt(36_000_000), chainID: 1)
        #expect(S.probeMatches(Self.probeAnswer(arb, randao: one), arb, real: arbReal, router: arbitrum, buy: true, maxFee: Self.maxFee, tip: 0))
        #expect(!S.probeMatches(Self.probeAnswer(arb), arb, real: arbReal, router: arbitrum, buy: true, maxFee: Self.maxFee, tip: 0))
        // OP: o bloco da compra tem de bater com o prevrandao real.
        let base = S.routers[8453]!
        let opBuy = try S.overrides(Self.header, router: base, draw: Self.draw, offset: 1, otherMiner: nil)
        #expect(S.probeMatches(Self.probeAnswer(opBuy), opBuy, real: Self.real(randao: Self.header.mixHash), router: base, buy: true, maxFee: Self.maxFee, tip: 0))
        #expect(!S.probeMatches(Self.probeAnswer(opBuy), opBuy, real: Self.real(randao: [UInt8](repeating: 9, count: 32)), router: base, buy: true, maxFee: Self.maxFee, tip: 0))
    }

    @Test("Sorteio nos limites; fracao vendida sem valor redondo; remetente fora dos reservados; gorjeta entre p25 e p75")
    func draws() {
        let wild = S.Draw(sender: Self.draw.sender, probe: Self.draw.probe, forwarder: Self.draw.forwarder, forwarderTail: [UInt8](repeating: 1, count: 40),
                          divisor: 5, gas: 1, balanceExtraPerMille: 0, gap: 10_000, soldPerMillion: 600_000, seed: [1], tipPosition: 9_999_999,
                          tipNoise: 99_999, minerOffset: 0)
        #expect(wild.divisor == 100 && wild.gas == 1_200_000 && wild.gap == 200 && wild.soldPerMillion == 600_001 && wild.seed.count == 32)
        #expect(wild.forwarderTail.count == 32 && wild.tipPosition == 1_000_000 && wild.tipNoise == 9_999 && wild.minerOffset == 1)
        #expect(S.sellAmount(BigUInt(1_000_000), draw: Self.draw) == BigUInt(777_777))
        #expect(S.tip(p25: 100, p75: 300, draw: Self.draw) == BigUInt(207))
        // Arbitrum: feeHistory zero, gorjeta zero, sem ruido.
        #expect(S.tip(p25: 0, p75: 0, draw: Self.draw).isZero)
        // Saldo: o limite do bloco com teto de 150 milhoes (Arbitrum tem 2^50).
        let huge = S.Header(number: 1, timestamp: 1, baseFee: 1, mixHash: Self.header.mixHash, miner: Self.header.miner, gasLimit: BigUInt.power(of: 2, 50))
        #expect(S.balance(value: 0, maxFee: 1, header: huge, draw: Self.draw) == BigUInt(2_000_000) * BigUInt(20) + BigUInt(300_000_000))
        #expect(S.Draw.isReserved(EVMAddress(bytes: [UInt8](repeating: 0, count: 19) + [0x09])!))
        #expect(S.Draw.isReserved(EVMAddress(bytes: [0x42] + [UInt8](repeating: 0, count: 18) + [0x15])!))
        #expect(S.Draw.isReserved(EVMAddress(bytes: [0xa4, 0xb0] + [UInt8](repeating: 0, count: 17) + [0x01])!))
        #expect(!S.Draw.isReserved(Self.draw.sender))
    }

    @Test("Os routers: embrulhado da Uniswap no app; Polygon fora; Pancake com 0,25%; quem e reconhecivel")
    func routers() {
        for (id, router) in S.routers {
            #expect(router.chainID == id)
            if let uniswap = UniswapDeployment.all[id] { #expect(uniswap.wrappedNative == router.wrappedNative, "\(id)") }
            #expect(!router.profile.minimumReserve.isZero && router.profile.blockSeconds >= 1)
        }
        #expect(S.routers[137] == nil)
        #expect(S.routers[56]?.feeNumerator == 9975)
        #expect(S.routers[1]?.profile.recognizable == false)
        for id: UInt64 in [8453, 42161, 10, 56, 130] { #expect(S.routers[id]?.profile.recognizable == true, "\(id)") }
    }

    @Test("Retornos: compra que reverte, token que nao le saldo, venda, rota direta e por encaminhador")
    func readings() {
        #expect(S.bought([Self.probe, Self.ok(Self.amounts(1_000_000_000)), Self.failed, Self.ok()]) == .reverted)
        #expect(S.bought([Self.probe, Self.ok(Self.amounts(1_000_000_000)), Self.ok(), Self.failed]) == .unreadable)
        #expect(S.bought([Self.probe, Self.ok(Self.amounts(1_000_000_000)), Self.ok(), Self.ok([1])]) == .unreadable)
        #expect(S.bought([Self.probe, Self.ok(Self.amounts(999_999)), Self.ok(), Self.ok(Self.word(1))]) == .tooSmall)
        #expect(S.bought([Self.probe, Self.failed, Self.ok(), Self.ok()]) == .noQuote)
        #expect(S.sold([Self.probe, Self.ok(), Self.ok(Self.amounts(400_000_000)), Self.ok(Self.word(7)), Self.ok(), Self.ok(Self.word(7 + 352_000_000))])
                == .taxBps(1_200, expectedOut: 400_000_000))
        #expect(S.sold([Self.probe, Self.failed, Self.ok(), Self.ok(), Self.ok(), Self.ok()]) == .reverted)
        // Entrega ao par: o que chegou vira a saida pela conta do V2; entrega que nao chega e impossivel.
        let reserves = Self.word(BigUInt(10) * BigUInt.power(of: 10, 18)) + Self.word(BigUInt.power(of: 10, 24)) + Self.word(0)
        let arrived = BigUInt.power(of: 10, 21)
        let delivered = S.delivered([Self.probe, Self.ok(), Self.ok(Self.word(BigUInt.power(of: 10, 24) + arrived)), Self.ok(reserves)], route: .direct,
                                    pair: Self.pair, router: Self.router, amount: arrived * BigUInt(100) / BigUInt(98))
        let inWithFee = arrived * BigUInt(997)
        let exact = inWithFee * (BigUInt(10) * BigUInt.power(of: 10, 18)) / (BigUInt.power(of: 10, 24) * BigUInt(1000) + inWithFee)
        // Mandou-se 100/98 do que chegou: a rota cobrou cerca de 2%.
        #expect(delivered == .out(exact * BigUInt(999) / BigUInt(1000), taxBps: 199))
        #expect(S.delivered([Self.probe, Self.ok(), Self.ok(Self.word(BigUInt.power(of: 10, 24))), Self.ok(reserves)], route: .direct, pair: Self.pair, router: Self.router, amount: 1) == .impossible)
        #expect(S.delivered([Self.probe, Self.ok(), Self.failed, Self.ok(), Self.ok()], route: .forwarder, pair: Self.pair, router: Self.router, amount: 1) == .impossible)
        #expect(S.swapped([Self.probe, Self.ok(), Self.ok(), Self.ok(Self.word(5)), Self.ok(), Self.ok(Self.word(9))], route: .forwarder) == .got(4))
        #expect(S.swapped([Self.probe, Self.ok(), Self.ok(Self.word(5)), Self.failed, Self.ok(Self.word(5))], route: .direct) == .reverted)
        // A cotacao da volta que reverte (o token mexeu no par no `approve`): venda fora do formato, que o simulador leva a
        // `saleRoundBroke`.
        #expect(S.sold([Self.probe, Self.ok(), Self.failed, Self.ok(Self.word(7)), Self.ok(), Self.ok(Self.word(7))]) == .malformed)
        #expect(S.sold([Self.probe, Self.ok(), Self.ok()]) == .malformed)
        // Os dois blocos da venda pelo router (o ultimo do salto e o da venda), na ordem de `sold(_:)`.
        #expect(S.sold(pre: [Self.ok(), Self.ok(Self.amounts(400_000_000)), Self.ok(Self.word(7))], sale: [Self.ok(), Self.probe, Self.ok(Self.word(7 + 352_000_000))])
                == .taxBps(1_200, expectedOut: 400_000_000))
        #expect(S.sold(pre: [Self.ok(), Self.ok(Self.amounts(400_000_000)), Self.ok(Self.word(7))], sale: [Self.failed, Self.probe, Self.ok(Self.word(7))]) == .reverted)
        #expect(S.sold(pre: [Self.failed, Self.ok(Self.amounts(400_000_000)), Self.ok(Self.word(7))], sale: [Self.ok(), Self.probe, Self.ok(Self.word(7))]) == .reverted)
        #expect(S.sold(pre: [Self.ok(), Self.ok(Self.amounts(999_999)), Self.ok(Self.word(7))], sale: [Self.ok(), Self.probe, Self.ok(Self.word(7))]) == .tooSmall)
        #expect(S.sold(pre: [Self.ok(), Self.ok()], sale: [Self.ok(), Self.probe, Self.ok()]) == .malformed)
        #expect(S.sold(pre: [Self.ok(), Self.ok(Self.amounts(400_000_000)), Self.ok(Self.word(7))], sale: [Self.ok(), Self.probe]) == .malformed)
        // O saldo do par e o token que responde: se ele reverte ou vem curto, a venda pela rota fica barrada, nao "nao
        // conferida". As reservas sao do par: essas, sim, ficam ilegiveis.
        #expect(S.delivered([Self.probe, Self.ok(), Self.failed, Self.ok(reserves)], route: .direct, pair: Self.pair, router: Self.router, amount: 1) == .impossible)
        #expect(S.delivered([Self.probe, Self.ok(), Self.ok([1]), Self.ok(reserves)], route: .direct, pair: Self.pair, router: Self.router, amount: 1) == .impossible)
        #expect(S.delivered([Self.probe, Self.ok(), Self.ok(Self.word(1)), Self.failed], route: .direct, pair: Self.pair, router: Self.router, amount: 1) == .unreadable)
    }

    // MARK: Veredito

    static func risk(_ sale: EVMSellOutcome?, _ subject: ContractRisk.Subject = .token(listed: false)) -> ContractRisk {
        ContractRisk.assess(evm: EVMContractEvidence(code: SyntheticBytecode.token([]), sale: sale), subject: subject)
    }

    static func sold(_ buy: Int, _ sell: Int?, direct: EVMSellOutcome.RouteSale = .passed, forwarder: EVMSellOutcome.RouteSale = .passed,
                     forwarderTax: Int? = nil, recognizable: Bool = false) -> EVMSellOutcome {
        .sold(EVMSaleTest(buyTaxBps: buy, routerSellTaxBps: sell, forwarderSellTaxBps: forwarderTax, direct: direct, forwarder: forwarder, block: 7,
                          recognizable: recognizable))
    }

    @Test("Ida e volta: 50% ou mais e alto, acima de 10% cautela; 0/0 e cautela fora da lista; a pior rota decide")
    func findings() {
        #expect(S.roundTripBps(buy: 3_000, sell: 3_000) == 5_100)
        #expect(S.roundTripBps(buy: 6_000, sell: nil) == 6_000)
        #expect(Self.risk(Self.sold(0, 6_000)).items == [ContractRisk.Item(finding: .transferTax(buyBps: 0, sellBps: 6_000, roundTripBps: 6_000), level: .high)])
        #expect(Self.risk(Self.sold(3_000, 3_000)).verdict == .high)
        #expect(Self.risk(Self.sold(600, 500)).items == [ContractRisk.Item(finding: .transferTax(buyBps: 600, sellBps: 500, roundTripBps: 1_070), level: .caution)])
        #expect(Self.risk(Self.sold(0, 0)).items == [ContractRisk.Item(finding: .transferTax(buyBps: 0, sellBps: 0, roundTripBps: 0), level: .caution)])
        #expect(Self.risk(Self.sold(0, 0), .token(listed: true)).verdict == .info)
        // A compra levou quase tudo: a venda nao foi medida, e a compra decide.
        #expect(Self.risk(Self.sold(9_000, nil)).items.first == ContractRisk.Item(finding: .transferTax(buyBps: 9_000, sellBps: nil, roundTripBps: 9_000), level: .high))
        // A taxa de venda do resultado e a pior rota.
        let worst = EVMSaleTest(buyTaxBps: 0, routerSellTaxBps: 100, directSellTaxBps: 2_000, forwarderSellTaxBps: 300, block: 1)
        #expect(worst.sellTaxBps == 2_000)
    }

    @Test("Rotas: direta ou por contrato que reverte, ou por contrato com 50%, e alto; nao conferida e cautela")
    func routeFindings() {
        #expect(Self.risk(Self.sold(0, 0, direct: .reverted)).items.first == ContractRisk.Item(finding: .sellOnlyThroughRouter, level: .high))
        #expect(Self.risk(Self.sold(0, 0, forwarder: .reverted)).items.first == ContractRisk.Item(finding: .sellOnlyThroughRouter, level: .high))
        #expect(Self.risk(Self.sold(0, 0, forwarderTax: 5_000)).findings.contains(.sellOnlyThroughRouter))
        #expect(Self.risk(Self.sold(0, 0, direct: .notChecked)).items.contains(ContractRisk.Item(finding: .directSaleUntested, level: .caution)))
        #expect(Self.risk(Self.sold(0, 0, recognizable: true)).items.contains(ContractRisk.Item(finding: .simulationRecognizable, level: .caution)))
        // Venda limitada: leva a taxa medida na venda pequena. Com 0%, cautela; com 60%, alto.
        let small = EVMSaleTest(buyTaxBps: 0, routerSellTaxBps: 0, direct: .notChecked, forwarder: .notChecked, block: 7)
        #expect(Self.risk(.sellLimitedInTest(small)).items == [
            ContractRisk.Item(finding: .sellLimitedInTest, level: .caution),
            ContractRisk.Item(finding: .transferTax(buyBps: 0, sellBps: 0, roundTripBps: 0), level: .caution),
        ])
        let taxed = EVMSaleTest(buyTaxBps: 0, routerSellTaxBps: 6_000, direct: .notChecked, forwarder: .notChecked, block: 7, recognizable: true)
        let taxedRisk = Self.risk(.sellLimitedInTest(taxed))
        #expect(taxedRisk.verdict == .high && taxedRisk.findings.contains(.simulationRecognizable))
        #expect(Self.risk(.tokenReadBroken).items == [ContractRisk.Item(finding: .tokenReadBroken, level: .high)])
    }

    @Test("Rodada da venda quebrada pelo token: o mesmo achado e o mesmo peso da venda que reverte")
    func saleRoundBroke() {
        #expect(Self.risk(.unavailable(.saleRoundBroke)).items == [ContractRisk.Item(finding: .sellReverted, level: .high)])
        #expect(Self.risk(.unavailable(.saleRoundBroke)).items == Self.risk(.sellReverted).items)
        #expect(Self.risk(.unavailable(.saleRoundBroke), .token(listed: true)).items == [ContractRisk.Item(finding: .sellReverted, level: .caution)])
        #expect(Self.risk(.unavailable(.saleRoundBroke), .token(listed: true)).items == Self.risk(.sellReverted, .token(listed: true)).items)
        #expect(!Self.risk(.unavailable(.saleRoundBroke)).findings.contains { $0.tag == .saleNotSimulated })
        #expect(Self.risk(.unavailable(.saleRoundBroke), .destination).nothingFound)
        // Os outros motivos continuam "nao testada", em cautela.
        for reason in [EVMSellUnavailable.timedOut, .providersDisagree, .providerUnsupported, .readFailed] {
            #expect(Self.risk(.unavailable(reason)).items == [ContractRisk.Item(finding: .saleNotSimulated(reason), level: .caution)], "\(reason)")
        }
    }

    @Test("Token EVM fora da lista nunca fica abaixo de cautela, com ou sem simulacao")
    func neverBelowCaution() {
        let outcomes: [EVMSellOutcome?] = [nil, Self.sold(0, 0), Self.sold(0, 0, direct: .notChecked), .buyReverted, .sellReverted,
            .sellLimitedInTest(EVMSaleTest(buyTaxBps: 0, routerSellTaxBps: 0, block: 7)), .tokenReadBroken]
            + [EVMSellUnavailable.noRouterOnNetwork, .notTestedOnNetwork, .noKnownPool, .lowLiquidity, .amountTooSmall, .providerUnsupported,
               .providersDisagree, .timedOut, .readFailed, .notRun, .saleRoundBroke].map { .unavailable($0) }
        for outcome in outcomes {
            let verdict = Self.risk(outcome).verdict
            #expect(verdict == .caution || verdict == .high, "\(String(describing: outcome))")
        }
        #expect(Self.risk(nil).items == [ContractRisk.Item(finding: .saleNotSimulated(.notRun), level: .caution)])
        #expect(Self.risk(nil, .token(listed: true)).nothingFound)
        #expect(Self.risk(.sellReverted, .destination).nothingFound)
        let empty = ContractRisk.assess(evm: EVMContractEvidence(code: .scan([])), subject: .token(listed: false))
        #expect(empty.findings == [.noCode, .saleNotSimulated(.notRun)])
    }
}
