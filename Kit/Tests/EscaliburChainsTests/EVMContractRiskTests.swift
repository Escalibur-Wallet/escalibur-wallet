import EscaliburCore
import Foundation
import Testing
@testable import EscaliburChains

/// Codigo de contrato montado a mao, no formato do despachante do solc: `DUP1 PUSH4 seletor
/// EQ PUSH2 destino JUMPI` por funcao, um REVERT de fallback e um corpo `JUMPDEST STOP` por
/// funcao. `firstBody` entra no corpo da primeira funcao (codigo vivo); `tail` vai depois
/// de tudo. Os casos de ataque sao os bytes dos portes em Python da revisao de 24/11/2026.
enum SyntheticBytecode {
    static func bytes(_ selector: UInt32) -> [UInt8] {
        [UInt8(selector >> 24 & 0xff), UInt8(selector >> 16 & 0xff), UInt8(selector >> 8 & 0xff), UInt8(selector & 0xff)]
    }

    static func contract(_ selectors: [UInt32], firstBody: [UInt8] = [], tail: [UInt8] = []) -> [UInt8] {
        var code: [UInt8] = [0x60, 0x80, 0x60, 0x40, 0x52, 0x60, 0x04, 0x36, 0x10, 0x61, 0, 0, 0x57, 0x60, 0x00, 0x35, 0x60, 0xe0, 0x1c]
        let revertAt = code.count + 11 * selectors.count
        code[10] = UInt8(revertAt >> 8)
        code[11] = UInt8(revertAt & 0xff)
        var bodies: [Int] = []
        var offset = revertAt + 5
        for index in selectors.indices {
            bodies.append(offset)
            offset += 2 + (index == 0 ? firstBody.count : 0)
        }
        for (index, selector) in selectors.enumerated() {
            code += [0x80, 0x63] + bytes(selector) + [0x14, 0x61, UInt8(bodies[index] >> 8), UInt8(bodies[index] & 0xff), 0x57]
        }
        code += [0x5b, 0x60, 0x00, 0x80, 0xfd]
        for index in selectors.indices { code += [0x5b] + (index == 0 ? firstBody : []) + [0x00] }
        return code + tail
    }

    /// As tres basicas e mais tres funcoes de leitura: um ERC-20 sem poder nenhum.
    static let plainToken: [UInt32] = [
        EVMKnownFunctions.transfer.selector, EVMKnownFunctions.balanceOf.selector, EVMKnownFunctions.transferFrom.selector,
        EVMKnownFunctions.approve.selector, EVMKnownFunctions.totalSupply.selector, EVMKnownFunctions.decimals.selector,
    ]

    static func token(_ extra: [EVMKnownFunction], firstBody: [UInt8] = [], tail: [UInt8] = []) -> EVMBytecodeScan {
        EVMBytecodeScan.scan(contract(plainToken + extra.map(\.selector), firstBody: firstBody, tail: tail))
    }

    static func address(_ last: UInt8) -> EVMAddress {
        EVMAddress(bytes: [UInt8](repeating: 0x11, count: 19) + [last])!
    }

    static func fixtureCode(_ name: String) throws -> [UInt8] {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/evm"))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let text = try #require(object["result"] as? String)
        return try #require([UInt8](hex: String(text.dropFirst(2))))
    }

    /// O primeiro indice de `pattern` em `code` a partir de `start`.
    static func index(of pattern: [UInt8], in code: [UInt8], from start: Int = 0) -> Int? {
        guard code.count >= pattern.count else { return nil }
        return (start...(code.count - pattern.count)).first { Array(code[$0..<($0 + pattern.count)]) == pattern }
    }

    static let blacklist = EVMKnownFunctions.powers[.blocklist]![0].selector
    /// O trecho escondido dos ataques: JUMPDEST, "DUP1 PUSH4 blacklist EQ POP", GAS
    /// DELEGATECALL POP, SELFDESTRUCT.
    static let hidden: [UInt8] = [0x5b, 0x80, 0x63] + bytes(blacklist) + [0x14, 0x50, 0x5a, 0xf4, 0x50, 0xff]

    /// A. Rodape que imita o metadado do solc (mapa CBOR de uma chave vazia), com o codigo
    /// escondido dentro e um salto do corpo para la.
    static func fakeTrailer() -> [UInt8] {
        let region: [UInt8] = [0xa1, 0x60, 0x00] + hidden
        let tail = [0xfe] + region + [UInt8(region.count >> 8), UInt8(region.count & 0xff)]
        var code = contract(plainToken, firstBody: [0x61, 0, 0, 0x56], tail: tail)
        let target = code.count - 2 - region.count + 3
        let push = index(of: [0x61, 0, 0, 0x56], in: code)!
        code[push + 1] = UInt8(target >> 8)
        code[push + 2] = UInt8(target & 0xff)
        return code
    }

    /// B. Salto calculado: PUSH1 a PUSH1 b ADD JUMP, com a + b no JUMPDEST escondido.
    static func computedJump() -> [UInt8] {
        let base = contract(plainToken, firstBody: [0x60, 0, 0x60, 0, 0x01, 0x56], tail: [0xfe])
        let target = base.count
        var code = base + hidden
        let at = index(of: [0x60, 0, 0x60, 0, 0x01, 0x56], in: code)!
        code[at + 1] = UInt8(target - 7)
        code[at + 3] = 7
        return code
    }

    /// C. Cadeia de `n` trechos `JUMPDEST PUSH2 proximo JUMP` antes do codigo escondido.
    static func chain(_ n: Int) -> [UInt8] {
        let base = contract(plainToken, firstBody: [0x61, 0, 0, 0x56], tail: [0xfe])
        let start = base.count
        var segments: [UInt8] = []
        for k in 0..<n {
            let next = start + (k + 1) * 5
            segments += [0x5b, 0x61, UInt8(next >> 8), UInt8(next & 0xff), 0x56]
        }
        var code = base + segments + hidden
        let push = index(of: [0x61, 0, 0, 0x56], in: base)!
        code[push + 1] = UInt8(start >> 8)
        code[push + 2] = UInt8(start & 0xff)
        return code
    }

    /// Proxy EIP-1967 feito a mao (137 bytes): despachante com as quatro basicas, e o
    /// DELEGATECALL atras de um JUMP por PUSH32.
    static func handmadeProxy() -> [UInt8] {
        let basics: [UInt32] = [0xa905_9cbb, 0x70a0_8231, 0x23b8_72dd, 0x095e_a7b3]
        func build(_ stub: Int) -> (code: [UInt8], jump: Int) {
            var c: [UInt8] = [0x60, 0x00, 0x35, 0x60, 0xe0, 0x1c]
            for s in basics { c += [0x80, 0x63] + bytes(s) + [0x14, 0x61, 0x00, 0x00, 0x57] }
            let jump = c.count
            c += [0x5b, 0x7f] + [UInt8](repeating: 0, count: 30) + [UInt8(stub >> 8), UInt8(stub & 0xff), 0x56]
            return (c, jump)
        }
        let stub = build(0).code.count
        var (code, jump) = build(stub)
        var i = 0
        while i + 3 < code.count {
            if code[i] == 0x61, code[i + 1] == 0, code[i + 2] == 0, code[i + 3] == 0x57 {
                code[i + 1] = UInt8(jump >> 8)
                code[i + 2] = UInt8(jump & 0xff)
            }
            i += 1
        }
        code += [0x5b, 0x36, 0x5f, 0x5f, 0x37, 0x5f, 0x5f, 0x36, 0x5f, 0x7f] + EVMProxySlots.implementation
            + [0x54, 0x5a, 0xf4, 0x3d, 0x5f, 0x5f, 0x3e, 0x3d, 0x5f, 0xf3]
        return code
    }

    /// Proxy cru (DELEGATECALL para o endereco do slot 0, fora do padrao), sem despachante.
    static let rawProxy = EVMBytecodeScan.scan([0x36, 0x5f, 0x5f, 0x37, 0x5f, 0x5f, 0x36, 0x5f, 0x5f, 0x54, 0x5a, 0xf4, 0x00])

    static func word(_ address: EVMAddress) -> [UInt8] { [UInt8](repeating: 0, count: 12) + address.bytes }
    static let zero = [UInt8](repeating: 0, count: 32)
}

@Suite("Leitura de contrato EVM: bytecode, proxy e veredito")
struct EVMContractRiskTests {
    typealias B = SyntheticBytecode
    static let unlisted = ContractRisk.Subject.token(listed: false)

    static func power(_ power: EVMOwnerPower) -> EVMKnownFunction { EVMKnownFunctions.powers[power]![0] }

    /// So o que o bytecode diz: o caso ganha uma venda simulada limpa (0%, venda direta que
    /// passou) e o achado dela sai do recorte. A venda simulada tem os testes dela em
    /// `EVMSellSimulationTests` (e ali o 0% e cautela, nunca silencio).
    static func assess(_ evidence: EVMContractEvidence, _ subject: ContractRisk.Subject = unlisted) -> ContractRisk {
        var evidence = evidence
        guard subject == unlisted, evidence.sale == nil else { return ContractRisk.assess(evm: evidence, subject: subject) }
        evidence.sale = .sold(EVMSaleTest(buyTaxBps: 0, routerSellTaxBps: 0, block: 1))
        let risk = ContractRisk.assess(evm: evidence, subject: subject)
        return ContractRisk(items: risk.items.filter { $0.finding != .transferTax(buyBps: 0, sellBps: 0, roundTripBps: 0) }, sale: risk.sale)
    }

    // MARK: Tabelas

    @Test("Cada seletor da tabela e o keccak do texto ao lado, e nenhum se repete")
    func selectorsAreKeccak() {
        for function in EVMKnownFunctions.all {
            #expect(Array(Hash.keccak256(Array(function.signature.utf8)).prefix(4)) == EVMKnownFunctions.calldata(function), "\(function.signature)")
        }
        let selectors = EVMKnownFunctions.all.map(\.selector)
        #expect(Set(selectors).count == selectors.count)
        for power in EVMOwnerPower.allCases { #expect(!(EVMKnownFunctions.powers[power] ?? []).isEmpty, "\(power)") }
    }

    @Test("Slots de proxy: EIP-1967 e keccak menos um; ZeppelinOS e o keccak")
    func proxySlots() {
        func minusOne(_ bytes: [UInt8]) -> [UInt8] {
            var out = bytes
            var index = out.count - 1
            while out[index] == 0 { out[index] = 0xff; index -= 1 }
            out[index] -= 1
            return out
        }
        func keccak(_ text: String) -> [UInt8] { Hash.keccak256(Array(text.utf8)) }
        #expect(EVMProxySlots.implementation == minusOne(keccak("eip1967.proxy.implementation")))
        #expect(EVMProxySlots.admin == minusOne(keccak("eip1967.proxy.admin")))
        #expect(EVMProxySlots.beacon == minusOne(keccak("eip1967.proxy.beacon")))
        #expect(EVMProxySlots.zeppelinImplementation == keccak("org.zeppelinos.proxy.implementation"))
        #expect(EVMProxySlots.zeppelinAdmin == keccak("org.zeppelinos.proxy.admin"))
    }

    @Test("Toda linha tem regra; na lista so nove ficam em cautela; destino tem coluna propria")
    func rulesTable() {
        let cautionWhenListed: Set<ContractRisk.Tag> = [
            .flaggedBySource, .noCode, .missingTokenFunctions, .selfDestruct, .delegatedToken, .sellReverted, .taxAboveHalf, .sellOnlyThroughRouter,
            .tokenReadBroken,
        ]
        for tag in ContractRisk.Tag.allCases {
            #expect(ContractRisk.rules[tag] != nil, "\(tag)")
            let listed = ContractRisk.level(tag, subject: .token(listed: true))
            #expect(listed == (cautionWhenListed.contains(tag) ? .caution : .info), "\(tag)")
        }
        for tag in [ContractRisk.Tag.noRecognizedFunctions, .delegateCall, .proxyWithoutAdmin, .unreadDelegation, .saleNotSimulated,
                    .taxMeasured, .directSaleUntested, .readsBlockData, .simulationRecognizable] {
            #expect(ContractRisk.level(tag, subject: Self.unlisted) == .caution)
            #expect(ContractRisk.level(tag, subject: .destination) == .info)
        }
        #expect(ContractRisk.level(.delegatedToken, subject: Self.unlisted) == .high)
        // Nenhuma linha depende do dono.
        #expect(ContractRisk.level(.burnOthers, subject: Self.unlisted) == .high)
    }

    // MARK: Leitura do bytecode

    @Test("Despachante: os seletores de PUSH4 + EQ, e as basicas de um ERC-20 sem achado")
    func dispatcher() {
        let scan = B.token([])
        #expect(scan.format == .legacy)
        #expect(scan.selectors == Set(B.plainToken))
        #expect(!scan.hasDelegateCall && !scan.hasSelfDestruct && !scan.hasCallCode)
        let risk = Self.assess(EVMContractEvidence(code: scan))
        #expect(risk.verdict == .nothingFound && risk.nothingFound)
    }

    @Test("PUSH3 com EQ e seletor que comeca com zero; GT do corte binario do solc tambem conta")
    func pushThreeAndBinarySplit() {
        let code: [UInt8] = [0x80, 0x62, 0x0e, 0xcb, 0x93, 0x14, 0x80, 0x63, 0xa9, 0x05, 0x9c, 0xbb, 0x11, 0x00]
        let scan = EVMBytecodeScan.scan(code)
        #expect(scan.selectors == [0x000e_cb93, 0xa905_9cbb])
    }

    @Test("Seletor no meio de um PUSH32 nao conta; alinhado a esquerda conta como constante (sintetico e Safe)")
    func pushThirtyTwoData() throws {
        let inside: [UInt8] = [0x7f, 0x63] + B.bytes(B.blacklist) + [0x14] + [UInt8](repeating: 0, count: 26) + [0x50]
        let compared: [UInt8] = [0x7f] + B.bytes(B.blacklist) + [UInt8](repeating: 0, count: 28) + [0x14, 0x50]
        let scan = B.token([], firstBody: inside)
        #expect(!scan.mentions(B.blacklist))
        #expect(scan.selectors == Set(B.plainToken))
        // Alinhado a esquerda (o seletor e zeros depois): o jeito do solc empurrar `bytes4`. Conta.
        let aligned = B.token([], firstBody: compared)
        #expect(aligned.mentions(B.blacklist) && !aligned.has(B.blacklist))

        // O proxy do Safe compara masterCopy() com um PUSH32 e tem DELEGATECALL.
        let code = try B.fixtureCode("eth_getCode-safe")
        let safe = EVMBytecodeScan.scan(code)
        #expect(safe.format == .legacy)
        // masterCopy() vai alinhado a esquerda num PUSH32: e constante (nao esta em familia nenhuma).
        #expect(safe.mentions(0xa619_486e) && safe.selectors.isEmpty)
        #expect(safe.hasDelegateCall && !safe.hasSelfDestruct && !safe.hasCallCode)
        // Metadado do solc conferido: a2 64 "ipfs" 58 22 ... 64 "solc" 43 ... 0033.
        #expect(EVMBytecodeScan.metadataLength(code) == 0x35)
        // Destino que e o Safe: DELEGATECALL para um slot fora do padrao, so para saber (o
        // envio ja avisa que o destino e contrato). Como token, cautela.
        let risk = Self.assess(EVMContractEvidence(code: safe), .destination)
        #expect(risk.items == [
            ContractRisk.Item(finding: .delegateCallWithoutProxy, level: .info),
            ContractRisk.Item(finding: .noRecognizedFunctions, level: .info),
        ])
        #expect(Self.assess(EVMContractEvidence(code: safe)).verdict == .caution)
    }

    @Test("Metadado conferido sai do despachante, mas o codigo alcancavel dentro dele conta")
    func metadataIsNotCode() throws {
        let fakeHash: [UInt8] = B.hidden + [UInt8](repeating: 0x42, count: 34 - B.hidden.count)
        let content: [UInt8] = [0xa2, 0x64] + Array("ipfs".utf8) + [0x58, 0x22] + fakeHash + [0x64] + Array("solc".utf8) + [0x43, 0x00, 0x08, 0x18]
        let tail = [0xfe] + content + [UInt8(content.count >> 8), UInt8(content.count & 0xff)]
        let code = B.contract(B.plainToken, tail: tail)
        #expect(EVMBytecodeScan.metadataLength(code) == content.count + 2)
        let scan = EVMBytecodeScan.scan(code)
        // O "hash" tem um JUMPDEST: o que vem depois dele pode rodar.
        #expect(scan.mentions(B.blacklist) && scan.hasSelfDestruct && scan.hasDelegateCall)
        // Para o despachante, o metadado nao conta.
        #expect(scan.selectors == Set(B.plainToken))
        // Sem JUMPDEST no hash, nada nele roda: nenhum opcode do acaso dos bytes conta.
        let quiet: [UInt8] = [0xa2, 0x64] + Array("ipfs".utf8) + [0x58, 0x22] + [0xff, 0xf4, 0xf2] + [UInt8](repeating: 0x42, count: 31)
            + [0x64] + Array("solc".utf8) + [0x43, 0x00, 0x08, 0x18]
        let calm = EVMBytecodeScan.scan(B.contract(B.plainToken, tail: [0xfe] + quiet + [0x00, UInt8(quiet.count)]))
        #expect(!calm.hasSelfDestruct && !calm.hasDelegateCall && !calm.hasCallCode)
    }

    @Test("CBOR conferido: chave fora da lista, tamanho errado, mais de 0x60 e Vyper nao sao metadado")
    func metadataStrict() {
        func trailer(_ cbor: [UInt8]) -> [UInt8] { B.contract(B.plainToken, tail: [0xfe] + cbor + [UInt8(cbor.count >> 8), UInt8(cbor.count & 0xff)]) }
        let ipfs: [UInt8] = [0x64] + Array("ipfs".utf8) + [0x58, 0x22] + [UInt8](repeating: 1, count: 34)
        let solc: [UInt8] = [0x64] + Array("solc".utf8) + [0x43, 0, 8, 0x18]
        #expect(EVMBytecodeScan.metadataLength(trailer([0xa2] + ipfs + solc)) == 53)
        // bzzr0 com 32 bytes (o do USDC) e experimental.
        let bzzr: [UInt8] = [0xa2, 0x65] + Array("bzzr0".utf8) + [0x58, 0x20] + [UInt8](repeating: 2, count: 32)
            + [0x6c] + Array("experimental".utf8) + [0xf5]
        #expect(EVMBytecodeScan.metadataLength(trailer(bzzr)) == bzzr.count + 2)
        // Chave estranha, hash curto, entrada a mais, byte sobrando, chave repetida.
        #expect(EVMBytecodeScan.metadataLength(trailer([0xa1, 0x60, 0x00])) == 0)
        #expect(EVMBytecodeScan.metadataLength(trailer([0xa1, 0x64] + Array("ipfs".utf8) + [0x58, 0x21] + [UInt8](repeating: 1, count: 33))) == 0)
        #expect(EVMBytecodeScan.metadataLength(trailer([0xa3] + ipfs + solc)) == 0)
        #expect(EVMBytecodeScan.metadataLength(trailer([0xa2] + ipfs + solc + [0x00])) == 0)
        #expect(EVMBytecodeScan.metadataLength(trailer([0xa2] + solc + solc)) == 0)
        // O rodape falso de 20003 bytes da revisao.
        let big: [UInt8] = [0xa1, 0x60, 0x00] + [UInt8](repeating: 0x5b, count: 20000)
        #expect(EVMBytecodeScan.metadataLength(B.contract(B.plainToken) + big + [UInt8(big.count >> 8), UInt8(big.count & 0xff)]) == 0)
    }

    @Test("Ataques A, B e C: rodape falso, salto calculado e cadeia longa dao o achado")
    func hiddenCode() {
        for (name, code) in [("A", B.fakeTrailer()), ("B", B.computedJump())] + [10, 62, 63, 64, 70].map({ ("C\($0)", B.chain($0)) }) {
            let scan = EVMBytecodeScan.scan(code)
            #expect(scan.mentions(B.blacklist) && scan.hasDelegateCall && scan.hasSelfDestruct, "\(name)")
            let risk = Self.assess(EVMContractEvidence(code: scan))
            #expect(risk.verdict == .high, "\(name)")
            #expect(risk.findings.contains(.selfDestruct) && risk.findings.contains(.delegateCallWithoutProxy), "\(name)")
            #expect(risk.findings.contains(.ownerPower(.blocklist, signatures: ["blacklist(address)"])), "\(name)")
        }
        #expect(EVMBytecodeScan.metadataLength(B.fakeTrailer()) == 0)
    }

    @Test("Despachante fora do molde: as cinco variantes da revisao dao o poder")
    func dispatcherVariants() {
        let variants: [String: [UInt8]] = [
            "JUMPDEST no meio": [0x80, 0x63] + B.bytes(B.blacklist) + [0x5b, 0x14, 0x50],
            "PUSH5": [0x80, 0x64, 0x00] + B.bytes(B.blacklist) + [0x14, 0x50],
            "SWAP SWAP": [0x80, 0x63] + B.bytes(B.blacklist) + [0x90, 0x90, 0x14, 0x50],
            "XOR ISZERO": [0x63] + B.bytes(B.blacklist) + [0x81, 0x18, 0x15, 0x50],
            "SUB ISZERO": [0x63] + B.bytes(B.blacklist) + [0x81, 0x03, 0x15, 0x50],
        ]
        for (name, body) in variants {
            let risk = Self.assess(EVMContractEvidence(code: B.token([], firstBody: body)))
            #expect(risk.items == [ContractRisk.Item(finding: .ownerPower(.blocklist, signatures: ["blacklist(address)"]), level: .caution)], "\(name)")
        }
    }

    @Test("Codigo depois de INVALID (o que uma fabrica carrega): conta a partir do primeiro JUMPDEST")
    func deadCodeAfterTerminator() {
        let child = B.contract([Self.power(.blocklist).selector, Self.power(.mint).selector], firstBody: [0xff])
        let scan = B.token([], tail: [0xfe] + child)
        // O despachante do filho vem antes do primeiro JUMPDEST dele: nao roda. O corpo, depois
        // de um JUMPDEST, roda.
        #expect(scan.selectors == Set(B.plainToken))
        #expect(!scan.mentions(Self.power(.blocklist).selector) && scan.hasSelfDestruct)
        // Sem JUMPDEST depois do terminador, nada roda.
        let quiet = B.token([], tail: [0xfe, 0x63] + B.bytes(B.blacklist) + [0x14, 0xff, 0xf4])
        #expect(!quiet.mentions(B.blacklist) && !quiet.hasSelfDestruct && !quiet.hasDelegateCall)
    }

    @Test("SELFDESTRUCT, CALLCODE e DELEGATECALL; SELFDESTRUCT e alto; como dado de PUSH nao conta")
    func liveOpcodes() {
        let scan = B.token([], firstBody: [0xf2, 0x50, 0xf4, 0x50, 0xff])
        #expect(scan.hasSelfDestruct && scan.hasCallCode && scan.hasDelegateCall)
        let risk = Self.assess(EVMContractEvidence(code: scan))
        #expect(risk.verdict == .high)
        #expect(risk.items.first == ContractRisk.Item(finding: .selfDestruct, level: .high))
        #expect(risk.findings.contains(.callCode) && risk.findings.contains(.delegateCallWithoutProxy))
        #expect(!B.token([], firstBody: [0x60, 0xff, 0x50]).hasSelfDestruct)
    }

    @Test("Codigo acima de 64 KB nao e lido: cautela")
    func tooLarge() {
        let scan = EVMBytecodeScan.scan([UInt8](repeating: 0x5b, count: EVMBytecodeScan.maxCodeSize + 1))
        #expect(scan.format == .unsupported)
        #expect(Self.assess(EVMContractEvidence(code: scan)).items == [ContractRisk.Item(finding: .unsupportedCode, level: .caution)])
        #expect(EVMBytecodeScan.scan([UInt8](repeating: 0x5b, count: EVMBytecodeScan.maxCodeSize)).format == .legacy)
    }

    @Test("Metadado do solc ao acaso quase nunca da opcode falso (conta do comentario do scan)")
    func metadataFalsePositiveRate() {
        var state: UInt64 = 0x9e37_79b9_7f4a_7c15
        func next() -> UInt8 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8(state >> 56)
        }
        var flagged = 0
        let runs = 2000
        for _ in 0..<runs {
            let hash = (0..<34).map { _ in next() }
            let cbor: [UInt8] = [0xa2, 0x64] + Array("ipfs".utf8) + [0x58, 0x22] + hash + [0x64] + Array("solc".utf8) + [0x43, 0x00, 0x08, 0x18]
            let scan = EVMBytecodeScan.scan(B.contract(B.plainToken, tail: [0xfe] + cbor + [0x00, UInt8(cbor.count)]))
            if scan.hasSelfDestruct || scan.hasDelegateCall || scan.hasCallCode { flagged += 1 }
        }
        #expect(flagged * 100 < runs * 2)
    }

    // MARK: Familias

    @Test("Cada familia de poder do dono aparece com as assinaturas; o nivel sai da tabela")
    func families() {
        let expected: [EVMOwnerPower: ContractRisk.Level] = [
            .blocklist: .caution, .freeze: .caution, .adjustableFee: .caution, .sellLimit: .caution, .tradingSwitch: .caution,
            .mint: .caution, .burnOthers: .high, .upgrade: .caution, .reclaimOwnership: .caution,
        ]
        for power in EVMOwnerPower.allCases {
            let functions = EVMKnownFunctions.powers[power]!
            let risk = Self.assess(EVMContractEvidence(code: B.token(functions)))
            #expect(risk.items == [ContractRisk.Item(finding: .ownerPower(power, signatures: functions.map(\.signature)), level: expected[power]!)], "\(power)")
        }
    }

    @Test("Token sem as basicas e alto; despachante nao achado e cautela no token, info no destino")
    func missingBasics() {
        let fake = EVMBytecodeScan.scan(B.contract([
            EVMKnownFunctions.balanceOf.selector, EVMKnownFunctions.totalSupply.selector, EVMKnownFunctions.decimals.selector,
            EVMKnownFunctions.approve.selector, Self.power(.mint).selector,
        ]))
        let risk = Self.assess(EVMContractEvidence(code: fake))
        #expect(risk.verdict == .high)
        #expect(risk.findings.contains(.missingTokenFunctions(missing: ["transfer(address,uint256)", "transferFrom(address,address,uint256)"])))

        let few = EVMBytecodeScan.scan(B.contract([EVMKnownFunctions.balanceOf.selector]))
        #expect(Self.assess(EVMContractEvidence(code: few)).items == [ContractRisk.Item(finding: .noRecognizedFunctions, level: .caution)])
        #expect(Self.assess(EVMContractEvidence(code: few), .destination).verdict == .info)
        #expect(Self.assess(EVMContractEvidence(code: fake), .destination).verdict == .caution)
    }

    @Test("Conta sem codigo, delegacao 7702 (token alto, destino info) e EOF")
    func formats() {
        let empty = EVMContractEvidence(code: .scan([]))
        #expect(Self.assess(empty).items == [ContractRisk.Item(finding: .noCode, level: .high)])
        #expect(Self.assess(empty, .destination).verdict == .nothingFound)

        let target = B.address(0x77)
        let delegated = EVMBytecodeScan.scan([0xef, 0x01, 0x00] + target.bytes)
        #expect(delegated.format == .delegation(target))
        #expect(Self.assess(EVMContractEvidence(code: delegated), .destination).items == [ContractRisk.Item(finding: .delegatedAccount(to: target), level: .info)])
        let token = Self.assess(EVMContractEvidence(code: delegated, delegationCode: B.token([], firstBody: [0xff])))
        #expect(token.items == [
            ContractRisk.Item(finding: .delegatedToken(to: target), level: .high),
            ContractRisk.Item(finding: .selfDestruct, level: .high),
        ])

        let eof = EVMBytecodeScan.scan([0xef, 0x00, 0x01, 0x01, 0x00, 0x04])
        #expect(eof.format == .unsupported)
        #expect(Self.assess(EVMContractEvidence(code: eof)).verdict == .caution)
    }

    // MARK: Proxy

    @Test("Clone minimo EIP-1167 e ERC-7511; 'fixo' so com a cadeia toda de clones e logica sem DELEGATECALL")
    func minimalClone() {
        let target = B.address(0x42)
        let clone = [0x36, 0x3d, 0x3d, 0x37, 0x3d, 0x3d, 0x3d, 0x36, 0x3d, 0x73] + target.bytes
            + [0x5a, 0xf4, 0x3d, 0x82, 0x80, 0x3e, 0x90, 0x3d, 0x91, 0x60, 0x2b, 0x57, 0xfd, 0x5b, 0xf3]
        #expect(EVMBytecodeScan.scan(clone).format == .minimalClone(implementation: target))
        let push0 = [0x36, 0x5f, 0x5f, 0x37, 0x5f, 0x5f, 0x36, 0x5f, 0x73] + target.bytes
            + [0x5a, 0xf4, 0x3d, 0x5f, 0x5f, 0x3e, 0x5f, 0x3d, 0x91, 0x60, 0x2a, 0x57, 0xfd, 0x5b, 0xf3]
        #expect(EVMBytecodeScan.scan(push0).format == .minimalClone(implementation: target))
        #expect(EVMBytecodeScan.scan(Array(clone.prefix(30)) + [0x00] + Array(clone.suffix(15))).format == .legacy)

        let unread = Self.assess(EVMContractEvidence(code: .scan(clone)))
        #expect(unread.findings == [.implementationMissing(target), .minimalClone(implementation: target, fixed: false)])

        let hop = EVMProxyReading(kind: .minimalClone, implementation: target, admin: nil)
        let read = Self.assess(EVMContractEvidence(code: .scan(clone), proxies: [hop], implementationCodes: [B.token([Self.power(.blocklist)])]))
        #expect(read.items == [
            ContractRisk.Item(finding: .ownerPower(.blocklist, signatures: ["blacklist(address)"]), level: .caution),
            ContractRisk.Item(finding: .minimalClone(implementation: target, fixed: true), level: .info),
        ])
        // E5: clone cuja implementacao e um proxy 1967 (slot lido no clone): nao e fixo.
        let impl = B.address(0x43)
        let viaProxy = Self.assess(EVMContractEvidence(
            code: .scan(clone), proxies: [hop, EVMProxyReading(kind: .eip1967, implementation: impl, admin: nil)],
            implementationCodes: [B.rawProxy, B.token([])]
        ))
        #expect(viaProxy.findings.contains(.minimalClone(implementation: target, fixed: false)))
        #expect(viaProxy.items.contains(ContractRisk.Item(finding: .upgradeableProxy(kind: .eip1967, implementation: impl, admin: nil), level: .caution)))
        // Clone cuja logica tem DELEGATECALL tambem nao e fixo.
        let delegating = Self.assess(EVMContractEvidence(code: .scan(clone), proxies: [hop], implementationCodes: [B.token([], firstBody: [0xf4, 0x50])]))
        #expect(delegating.findings.contains(.minimalClone(implementation: target, fixed: false)))
        #expect(delegating.items.contains(ContractRisk.Item(finding: .delegateCall, level: .caution)))
    }

    @Test("Slots: o empurrado vence; EIP-1967 vence ZeppelinOS; beacon; palavra suja e achado")
    func resolveSlots() {
        let impl = B.address(1), admin = B.address(2), beacon = B.address(3), other = B.address(9)
        let zero = B.zero
        let handmade = EVMBytecodeScan.scan(B.handmadeProxy())
        #expect(EVMProxyReading.resolve(words: [zero, zero, zero, zero, zero], code: handmade) == nil)
        #expect(EVMProxyReading.resolve(words: [B.word(impl), B.word(admin), zero, B.word(other), zero], code: handmade)
                == EVMProxyReading(kind: .eip1967, implementation: impl, admin: admin, confirmed: true))
        // O codigo empurra o slot do ZeppelinOS e nao o do 1967: vence o empurrado.
        let usdcLike = EVMBytecodeScan.scan([0x7f] + EVMProxySlots.zeppelinImplementation + [0x54, 0x5a, 0xf4, 0x00])
        #expect(EVMProxyReading.resolve(words: [B.word(other), zero, zero, B.word(impl), B.word(admin)], code: usdcLike)
                == EVMProxyReading(kind: .zeppelinOS, implementation: impl, admin: admin, confirmed: true))
        // Nenhum empurrado: o primeiro preenchido, sem confirmacao; com requirePushedSlot, nada.
        #expect(EVMProxyReading.resolve(words: [zero, zero, B.word(beacon), zero, zero], code: B.rawProxy)
                == EVMProxyReading(kind: .eip1967Beacon, implementation: nil, admin: nil, beacon: beacon, confirmed: false))
        #expect(EVMProxyReading.resolve(words: [B.word(impl), zero, zero, zero, zero], code: B.rawProxy, requirePushedSlot: true) == nil)
        var dirty = B.word(impl)
        dirty[0] = 1
        #expect(EVMProxySlots.address(inWord: dirty) == nil)
        #expect(EVMProxyReading.malformedSlots(words: [dirty, zero, zero, zero, B.word(admin)]) == [0])
        let risk = Self.assess(EVMContractEvidence(code: B.rawProxy, malformedSlots: [0]))
        #expect(risk.items.contains(ContractRisk.Item(finding: .malformedProxySlot(slot: EVMProxySlots.implementation), level: .caution)))
        #expect(EVMProxyReading.resolve(words: [zero], code: handmade) == nil)
    }

    @Test("Proxy feito a mao de 137 bytes: DELEGATECALL atras de JUMP por PUSH32 aparece")
    func handmadeProxy() {
        let code = B.handmadeProxy()
        #expect(code.count == 137)
        let scan = EVMBytecodeScan.scan(code)
        #expect(scan.hasDelegateCall)
        #expect(scan.selectors == [0xa905_9cbb, 0x70a0_8231, 0x23b8_72dd, 0x095e_a7b3])
        #expect(scan.pushedSlots == [EVMProxySlots.implementation])
        // Sem os slots lidos: a implementacao falta, e "nao e token" nao sai.
        let bare = Self.assess(EVMContractEvidence(code: scan))
        #expect(bare.items == [ContractRisk.Item(finding: .delegateCallWithoutProxy, level: .caution)])
        // Com o slot, a implementacao lida e confirmada.
        let impl = B.address(5)
        let proxy = EVMProxyReading.resolve(words: [B.word(impl), B.zero, B.zero, B.zero, B.zero], code: scan)!
        #expect(proxy.confirmed)
        let read = Self.assess(EVMContractEvidence(code: scan, proxies: [proxy], implementationCodes: [B.token([])]))
        #expect(read.items == [ContractRisk.Item(finding: .upgradeableProxy(kind: .eip1967, implementation: impl, admin: nil), level: .caution)])
    }

    @Test("Proxy do USDC gravado: funcoes de admin, DELEGATECALL, slot do ZeppelinOS empurrado, sem SELFDESTRUCT")
    func usdcProxyFixture() throws {
        let scan = EVMBytecodeScan.scan(try B.fixtureCode("eth_getCode-usdc"))
        #expect(scan.format == .legacy)
        #expect(scan.selectors == [0x3659_cfe6, 0x4f1e_f286, 0x5c60_da1b, 0x8f28_3970, 0xf851_a440])
        #expect(scan.hasDelegateCall && !scan.hasSelfDestruct && !scan.hasCallCode)
        #expect(!scan.readsBlockEnvironment && !scan.pushesLiteralAddress)
        #expect(scan.pushedSlots.contains(EVMProxySlots.zeppelinImplementation))
        let impl = B.address(0xaa), admin = B.address(0xbb)
        let proxy = EVMProxyReading.resolve(words: [B.zero, B.zero, B.zero, B.word(impl), B.word(admin)], code: scan)
        #expect(proxy == EVMProxyReading(kind: .zeppelinOS, implementation: impl, admin: admin, confirmed: true))
    }

    /// A implementacao de um token de emissor: as basicas, bloqueio, pausa, cunhagem e o
    /// dono, como o FiatToken do USDC.
    static let issuerImplementation = B.token([
        EVMKnownFunctions.owner, EVMKnownFunctions.paused, EVMKnownFunctions.transferOwnership,
        EVMKnownFunctions.powers[.blocklist]![0], EVMKnownFunctions.powers[.blocklist]![1], EVMKnownFunctions.powers[.blocklist]![2],
        EVMKnownFunctions.powers[.freeze]![0], EVMKnownFunctions.powers[.freeze]![1],
        EVMKnownFunctions.powers[.mint]![0], EVMKnownFunctions.powers[.mint]![4],
    ])

    @Test("Token verificado (USDC): poderes do emissor viram info; fora da lista, cautela; golpe na lista, cautela")
    func verifiedTokenIsInfo() throws {
        let scan = EVMBytecodeScan.scan(try B.fixtureCode("eth_getCode-usdc"))
        let impl = B.address(0xaa), admin = B.address(0xbb), owner = B.address(0xcc)
        let evidence = EVMContractEvidence(
            code: scan, proxies: [EVMProxyReading(kind: .zeppelinOS, implementation: impl, admin: admin)],
            implementationCodes: [Self.issuerImplementation], owner: .active(owner), paused: false, decimals: 6, totalSupply: BigUInt(1_000_000)
        )
        let listed = TokenRegistry.listed(chainID: "ethereum", kind: .token(contract: "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48")) != nil
        #expect(listed)
        let verified = Self.assess(evidence, .token(listed: listed))
        #expect(verified.verdict == .info)
        #expect(verified.findings.contains(.upgradeableProxy(kind: .zeppelinOS, implementation: impl, admin: admin)))
        #expect(verified.findings.contains(.ownerPower(.blocklist, signatures: ["blacklist(address)", "unBlacklist(address)", "isBlacklisted(address)"])))
        #expect(verified.findings.contains(.ownerPower(.mint, signatures: ["mint(address,uint256)", "configureMinter(address,uint256)"])))
        #expect(verified.findings.contains(.owner(owner)))
        #expect(Self.assess(evidence).verdict == .caution)
        #expect(Self.assess(evidence, .token(listed: false)).items.first { $0.finding.tag == .proxyWithAdmin }?.level == .caution)
        #expect(ContractRisk.assess(evm: evidence, subject: Self.unlisted, flaggedBySource: true).verdict == .high)
        #expect(ContractRisk.assess(evm: evidence, subject: .token(listed: true), flaggedBySource: true).verdict == .caution)
        // E8: token da lista com a implementacao trocada por uma com SELFDESTRUCT e queima.
        var swapped = evidence
        swapped.implementationCodes = [B.token([Self.power(.burnOthers)], firstBody: [0xff])]
        let risk = Self.assess(swapped, .token(listed: true))
        #expect(risk.verdict == .caution)
        #expect(risk.items.first == ContractRisk.Item(finding: .selfDestruct, level: .caution))
    }

    @Test("Proxy: beacon conta com admin; isca de slot; implementacao sem codigo; cadeia quebrada")
    func proxyCases() {
        let impl = B.address(4), beacon = B.address(3)
        // E1: beacon com implementacao limpa: o dono do beacon troca tudo.
        let e1 = Self.assess(EVMContractEvidence(
            code: B.rawProxy, proxies: [EVMProxyReading(kind: .eip1967Beacon, implementation: impl, admin: nil, beacon: beacon)],
            implementationCodes: [B.token([])]
        ))
        #expect(e1.items == [ContractRisk.Item(finding: .upgradeableProxy(kind: .eip1967Beacon, implementation: impl, admin: nil), level: .caution)])
        #expect(e1.items.first?.finding.tag == .proxyWithAdmin)
        // E6: slot 1967 que o codigo do proxy nao usa: implementacao nao confirmada.
        let e6 = Self.assess(EVMContractEvidence(
            code: B.rawProxy, proxies: [EVMProxyReading(kind: .eip1967, implementation: impl, admin: nil, confirmed: false)],
            implementationCodes: [B.token([])]
        ))
        #expect(e6.items.contains(ContractRisk.Item(finding: .implementationUnconfirmed(impl), level: .caution)))
        #expect(e6.items.contains(ContractRisk.Item(finding: .upgradeableProxy(kind: .eip1967, implementation: impl, admin: nil), level: .caution)))
        // Beacon mudo: implementacao nao achada; sem "faltam as basicas".
        let mute = Self.assess(EVMContractEvidence(
            code: B.rawProxy, proxies: [EVMProxyReading(kind: .eip1967Beacon, implementation: nil, admin: nil, beacon: beacon)],
            chainProblem: .unknownImplementation
        ))
        #expect(mute.items.contains(ContractRisk.Item(finding: .implementationMissing(nil), level: .caution)))
        // No destino, o beacon mudo continua cautela (so o DELEGATECALL sem proxy, o Safe, e info).
        let muteDestination = Self.assess(EVMContractEvidence(
            code: B.rawProxy, proxies: [EVMProxyReading(kind: .eip1967Beacon, implementation: nil, admin: nil, beacon: beacon)],
            chainProblem: .unknownImplementation
        ), .destination)
        #expect(muteDestination.items.contains(ContractRisk.Item(finding: .implementationMissing(nil), level: .caution)))
        #expect(!mute.findings.contains { $0.tag == .missingTokenFunctions })
        // Implementacao com delegacao 7702, laco e cadeia longa.
        for problem in [EVMProxyChainProblem.notLegacy(impl), .loop(impl), .noCode(impl)] {
            let risk = Self.assess(EVMContractEvidence(
                code: B.rawProxy, proxies: [EVMProxyReading(kind: .eip1967, implementation: impl, admin: nil)],
                implementationCodes: [.scan([0xef, 0x01, 0x00] + impl.bytes)], chainProblem: problem
            ))
            #expect(risk.items.contains(ContractRisk.Item(finding: .implementationMissing(impl), level: .caution)), "\(problem)")
        }
        // Slot preenchido num codigo sem DELEGATECALL.
        let idle = Self.assess(EVMContractEvidence(code: B.token([]), idleProxySlot: impl))
        #expect(idle.items == [ContractRisk.Item(finding: .implementationUnconfirmed(impl), level: .caution)])
        // E7: ERC-20 completo com DELEGATECALL para uma biblioteca trocavel.
        #expect(Self.assess(EVMContractEvidence(code: B.token([], firstBody: [0x5a, 0xf4, 0x50]))).items
                == [ContractRisk.Item(finding: .delegateCallWithoutProxy, level: .caution)])
        // E4: proxy proprio sem despachante.
        #expect(Self.assess(EVMContractEvidence(code: B.rawProxy)).items == [
            ContractRisk.Item(finding: .delegateCallWithoutProxy, level: .caution),
            ContractRisk.Item(finding: .noRecognizedFunctions, level: .caution),
        ])
    }

    @Test("Dados do bloco num token (BASEFEE, PREVRANDAO, COINBASE, GASLIMIT, GASPRICE, BLOBBASEFEE, L1Block, ArbSys) sao cautela; nao dispara no USDC nem no Safe")
    func blockEnvironment() throws {
        let l1Block: [UInt8] = [0x73, 0x42] + [UInt8](repeating: 0, count: 18) + [0x15, 0x50]
        let arbSys: [UInt8] = [0x73] + [UInt8](repeating: 0, count: 19) + [0x64, 0x50]
        for body in [[0x48, 0x50], [0x44, 0x50], [0x41, 0x50], [0x45, 0x50], [0x3a, 0x50], [0x4a, 0x50], l1Block, arbSys] as [[UInt8]] {
            #expect(B.token([], firstBody: body).readsBlockEnvironment, "\(body)")
        }
        // O numero 100 num PUSH1 nao e o ArbSys.
        #expect(!B.token([], firstBody: [0x60, 0x64, 0x50]).readsBlockEnvironment)
        for opcode: UInt8 in [0x48, 0x44] {
            let scan = B.token([], firstBody: [opcode, 0x50])
            #expect(scan.readsBlockEnvironment)
            #expect(Self.assess(EVMContractEvidence(code: scan)).items == [ContractRisk.Item(finding: .readsBlockData, level: .caution)])
            #expect(Self.assess(EVMContractEvidence(code: scan), .destination).nothingFound)
        }
        // Como dado de PUSH, nao.
        #expect(!B.token([], firstBody: [0x61, 0x48, 0x44, 0x50]).readsBlockEnvironment)
        #expect(!EVMBytecodeScan.scan(try B.fixtureCode("eth_getCode-usdc")).readsBlockEnvironment)
        #expect(!EVMBytecodeScan.scan(try B.fixtureCode("eth_getCode-safe")).readsBlockEnvironment)
    }

    @Test("Slot empurrado com um PUSH20 de endereco fixo vivo: implementacao sem confirmacao; a mascara 0xff..ff nao conta")
    func literalAddress() throws {
        let impl = B.address(8)
        let words = [B.word(impl), B.zero, B.zero, B.zero, B.zero]
        let literal = EVMBytecodeScan.scan([0x73] + B.address(9).bytes + [0x50, 0x7f] + EVMProxySlots.implementation + [0x54, 0x5a, 0xf4, 0x00])
        #expect(literal.pushesLiteralAddress)
        #expect(EVMProxyReading.resolve(words: words, code: literal)?.confirmed == false)
        let mask = EVMBytecodeScan.scan([0x73] + [UInt8](repeating: 0xff, count: 20) + [0x16, 0x7f] + EVMProxySlots.implementation + [0x54, 0x5a, 0xf4, 0x00])
        #expect(!mask.pushesLiteralAddress)
        #expect(EVMProxyReading.resolve(words: words, code: mask)?.confirmed == true)
        // Os proxies reais: o do USDC continua confirmado, e o do Safe so tem a mascara.
        #expect(!EVMBytecodeScan.scan(try B.fixtureCode("eth_getCode-safe")).pushesLiteralAddress)
        #expect(EVMProxyReading.resolve(words: words, code: EVMBytecodeScan.scan(B.handmadeProxy()))?.confirmed == true)
    }

    // MARK: Dono

    @Test("Dono renunciado nao rebaixa nada: owner() zero com burn(address,uint256) e alto")
    func ownerRenounced() {
        let powers = [Self.power(.blocklist), Self.power(.mint), Self.power(.adjustableFee), Self.power(.burnOthers)]
        let renounced = Self.assess(EVMContractEvidence(code: B.token(powers), owner: .renounced))
        #expect(renounced.verdict == .high)
        #expect(renounced.items.contains(ContractRisk.Item(finding: .ownerPower(.burnOthers, signatures: ["burn(address,uint256)"]), level: .high)))
        #expect(renounced.items.contains(ContractRisk.Item(finding: .ownerPower(.mint, signatures: ["mint(address,uint256)"]), level: .caution)))
        #expect(renounced.items.contains(ContractRisk.Item(finding: .ownerRenounced, level: .info)))
        #expect(Self.assess(EVMContractEvidence(code: B.token(powers), owner: .active(B.address(5)))).verdict == .high)
        // Dono pendente e afins.
        let pending = B.token([EVMKnownFunction(0xe30c_3978, "pendingOwner()"), EVMKnownFunction(0x79ba_5097, "acceptOwnership()")])
        #expect(Self.assess(EVMContractEvidence(code: pending, owner: .renounced)).items.first
                == ContractRisk.Item(finding: .ownerPower(.reclaimOwnership, signatures: ["acceptOwnership()", "pendingOwner()"]), level: .caution))
    }

    @Test("owner(): zero e 0xdead sao renuncia; palavra suja nao e lida; ativo vence na combinacao")
    func ownerWord() {
        let zero = [UInt8](repeating: 0, count: 32)
        #expect(EVMOwnerReading.from(word: zero) == .renounced)
        #expect(EVMOwnerReading.from(word: [UInt8](repeating: 0, count: 30) + [0xde, 0xad]) == .renounced)
        #expect(EVMOwnerReading.dead.checksummed == "0x000000000000000000000000000000000000dEaD")
        #expect(EVMOwnerReading.from(word: B.word(B.address(7))) == .active(B.address(7)))
        #expect(EVMOwnerReading.from(word: [1] + [UInt8](repeating: 0, count: 31)) == .unread)
        #expect(EVMOwnerReading.combined([.renounced, .active(B.address(7))]) == .active(B.address(7)))
        #expect(EVMOwnerReading.combined([.renounced, .unread]) == .unread)
        #expect(EVMOwnerReading.combined([]) == .notExposed)
    }

    @Test("Sondas: owner() e getOwner() as duas; pausado, supply zero e sonda sem resposta")
    func probes() {
        let scan = B.token([EVMKnownFunctions.owner, EVMKnownFunctions.getOwner, EVMKnownFunctions.paused])
        #expect(EVMContractEvidence.probes(scan.constants) == [
            EVMKnownFunctions.owner, EVMKnownFunctions.getOwner, EVMKnownFunctions.paused, EVMKnownFunctions.decimals, EVMKnownFunctions.totalSupply,
        ])
        #expect(EVMContractEvidence.probes([]).isEmpty)
        let risk = Self.assess(EVMContractEvidence(code: scan, paused: true, totalSupply: BigUInt(), unreadProbes: ["owner()"]))
        #expect(risk.items == [
            ContractRisk.Item(finding: .paused, level: .caution),
            ContractRisk.Item(finding: .probeUnread(signature: "owner()"), level: .caution),
            ContractRisk.Item(finding: .zeroSupply, level: .info),
        ])
    }
}

// MARK: Solana

@Suite("Leitura do mint da Solana: autoridades e Token-2022")
struct SolanaMintControlTests {
    static let authority = try! SolanaPublicKey(bytes: [UInt8](repeating: 7, count: 32))
    static let other = try! SolanaPublicKey(bytes: [UInt8](repeating: 9, count: 32))
    static let none = [UInt8](repeating: 0, count: 32)

    /// O mint do Token (82 bytes), montado como o programa grava.
    static func mint(mintAuthority: SolanaPublicKey?, freezeAuthority: SolanaPublicKey?, supply: UInt64 = 1_000, decimals: UInt8 = 6) -> [UInt8] {
        func option(_ key: SolanaPublicKey?) -> [UInt8] {
            guard let key else { return [0, 0, 0, 0] + [UInt8](repeating: 0, count: 32) }
            return [1, 0, 0, 0] + key.bytes
        }
        return option(mintAuthority) + le64(supply) + [decimals, 1] + option(freezeAuthority)
    }

    static func le64(_ value: UInt64) -> [UInt8] { (0..<8).map { UInt8(value >> (8 * $0) & 0xff) } }

    static func tlv(_ type: UInt16, _ value: [UInt8]) -> [UInt8] {
        [UInt8(type & 0xff), UInt8(type >> 8), UInt8(value.count & 0xff), UInt8(value.count >> 8)] + value
    }

    /// Token-2022: o mint, o preenchimento ate 165, o tipo 1 (mint) e os TLVs.
    static func mint2022(_ base: [UInt8], _ extensions: [[UInt8]]) -> [UInt8] {
        base + [UInt8](repeating: 0, count: 165 - base.count) + [1] + extensions.flatMap { $0 }
    }

    static func fee(authority: SolanaPublicKey?, older: UInt16, newer: UInt16, maximum: UInt64) -> [UInt8] {
        func le16(_ value: UInt16) -> [UInt8] { [UInt8(value & 0xff), UInt8(value >> 8)] }
        return (authority?.bytes ?? none) + none + le64(0)
            + le64(600) + le64(maximum) + le16(older) + le64(605) + le64(maximum / 2) + le16(newer)
    }

    @Test("Token: autoridade de cunhagem ativa e cautela; as duas renunciadas, nada encontrado")
    func classicMint() throws {
        let control = try SolanaMintControl.decode(Self.mint(mintAuthority: Self.authority, freezeAuthority: nil), program: .token)
        #expect(control.mintAuthority == Self.authority && control.freezeAuthority == nil && control.supply == 1_000 && control.decimals == 6)
        #expect(ContractRisk.assess(solanaMint: control, listed: false).items == [
            ContractRisk.Item(finding: .mintAuthority(Self.authority), level: .caution),
            ContractRisk.Item(finding: .saleNotSimulated(.notTestedOnNetwork), level: .caution),
        ])
        // As duas renunciadas: fora da lista, ainda cautela, porque a venda nao e testada nesta rede.
        let renounced = try SolanaMintControl.decode(Self.mint(mintAuthority: nil, freezeAuthority: nil), program: .token)
        #expect(ContractRisk.assess(solanaMint: renounced, listed: false).items == [ContractRisk.Item(finding: .saleNotSimulated(.notTestedOnNetwork), level: .caution)])
        #expect(ContractRisk.assess(solanaMint: renounced, listed: true).nothingFound)
        let frozen = try SolanaMintControl.decode(Self.mint(mintAuthority: nil, freezeAuthority: Self.other), program: .token)
        #expect(ContractRisk.assess(solanaMint: frozen, listed: false).findings == [.freezeAuthority(Self.other), .saleNotSimulated(.notTestedOnNetwork)])
        let usdcLike = try SolanaMintControl.decode(Self.mint(mintAuthority: Self.authority, freezeAuthority: Self.other), program: .token)
        #expect(ContractRisk.assess(solanaMint: usdcLike, listed: true).verdict == .info)
    }

    @Test("Token-2022: taxa, delegado permanente, gancho, intransferivel, congelado, pausado, desconhecida e autoridades")
    func token2022Extensions() throws {
        let data = Self.mint2022(Self.mint(mintAuthority: nil, freezeAuthority: nil), [
            Self.tlv(1, Self.fee(authority: Self.authority, older: 100, newer: 250, maximum: 5_000)),
            Self.tlv(12, Self.other.bytes),
            Self.tlv(14, Self.authority.bytes + Self.other.bytes),
            Self.tlv(9, []),
            Self.tlv(6, [2]),
            Self.tlv(26, Self.other.bytes + [1]),
            Self.tlv(18, [UInt8](repeating: 3, count: 64)),
            Self.tlv(999, [1, 2, 3]),
        ])
        let control = try SolanaMintControl.decode(data, program: .token2022)
        #expect(control.transferFeeAuthority == Self.authority && control.transferHookAuthority == Self.authority && control.pauseAuthority == Self.other)
        #expect(control.extensions == [
            .transferFee(basisPoints: 250, maximumFee: BigUInt(5_000)), .permanentDelegate, .transferHook, .nonTransferable,
            .defaultAccountStateFrozen, .paused, .unknown("type 999"),
        ])
        let risk = ContractRisk.assess(solanaMint: control, listed: false)
        #expect(risk.verdict == .high)
        #expect(Set(risk.items.prefix(2).map(\.finding.tag)) == [.permanentDelegate, .nonTransferable])
        #expect(risk.findings.contains(.pauseAuthority(Self.other)) && risk.findings.contains(.transferHookAuthority(Self.authority)))
        #expect(ContractRisk.assess(solanaMint: control, listed: true).verdict == .info)
    }

    @Test("Token-2022: autoridade de pausa e de gancho, mesmo inativas, sao cautela; tudo nulo nao conta")
    func token2022Authorities() throws {
        let quiet = try SolanaMintControl.decode(Self.mint2022(Self.mint(mintAuthority: nil, freezeAuthority: nil), [
            Self.tlv(1, Self.fee(authority: nil, older: 0, newer: 0, maximum: 0)),
            Self.tlv(12, Self.none),
            Self.tlv(14, Self.none + Self.none),
            Self.tlv(6, [1]),
            Self.tlv(26, Self.none + [0]),
            Self.tlv(19, [UInt8](repeating: 5, count: 40)),
        ]), program: .token2022)
        #expect(quiet.extensions.isEmpty && quiet.transferFeeAuthority == nil && quiet.pauseAuthority == nil && quiet.transferHookAuthority == nil)
        #expect(ContractRisk.assess(solanaMint: quiet, listed: true).nothingFound)
        #expect(ContractRisk.assess(solanaMint: quiet, listed: false).findings == [.saleNotSimulated(.notTestedOnNetwork)])

        let armed = try SolanaMintControl.decode(Self.mint2022(Self.mint(mintAuthority: nil, freezeAuthority: nil), [
            Self.tlv(1, Self.fee(authority: Self.other, older: 0, newer: 0, maximum: 0)),
            Self.tlv(14, Self.authority.bytes + Self.none),
            Self.tlv(26, Self.authority.bytes + [0]),
        ]), program: .token2022)
        #expect(armed.extensions.isEmpty)
        #expect(ContractRisk.assess(solanaMint: armed, listed: false).items == [
            ContractRisk.Item(finding: .transferFeeAuthority(Self.other), level: .caution),
            ContractRisk.Item(finding: .pauseAuthority(Self.authority), level: .caution),
            ContractRisk.Item(finding: .transferHookAuthority(Self.authority), level: .caution),
            ContractRisk.Item(finding: .saleNotSimulated(.notTestedOnNetwork), level: .caution),
        ])
    }

    @Test("Conta curta, nao inicializada, tipo errado e TLV cortado sao recusados")
    func malformed() {
        let base = Self.mint(mintAuthority: nil, freezeAuthority: nil)
        #expect(throws: SolanaMintControl.DecodeError.tooShort) { try SolanaMintControl.decode(Array(base.prefix(81)), program: .token) }
        var uninitialized = base
        uninitialized[45] = 0
        #expect(throws: SolanaMintControl.DecodeError.notInitialized) { try SolanaMintControl.decode(uninitialized, program: .token) }
        var account = Self.mint2022(base, [Self.tlv(9, [])])
        account[165] = 2
        #expect(throws: SolanaMintControl.DecodeError.notAMint) { try SolanaMintControl.decode(account, program: .token2022) }
        let cut = Array(Self.mint2022(base, [Self.tlv(12, Self.other.bytes)]).dropLast(4))
        #expect(throws: SolanaMintControl.DecodeError.malformedExtension) { try SolanaMintControl.decode(cut, program: .token2022) }
        var badOption = base
        badOption[0] = 2
        #expect(throws: SolanaMintControl.DecodeError.malformedExtension) { try SolanaMintControl.decode(badOption, program: .token) }
    }
}
