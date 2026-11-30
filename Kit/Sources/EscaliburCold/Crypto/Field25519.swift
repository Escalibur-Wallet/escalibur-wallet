/// Elemento do corpo GF(2^255 - 19), em cinco membros de 51 bits.
///
/// So serve ao Elligator 2 do pareamento por codigo (CPace): o X25519 em si vem do CryptoKit, que nao expoe
/// a aritmetica do corpo. Tudo em tempo constante em relacao aos valores: sem desvio nem indice que dependa
/// deles. Os expoentes de `power` sao constantes publicas do protocolo, e o laco anda sobre os bits delas.
struct Field25519: Sendable {
    private static let mask: UInt64 = (1 << 51) - 1
    var l0: UInt64, l1: UInt64, l2: UInt64, l3: UInt64, l4: UInt64

    static let zero = Field25519(l0: 0, l1: 0, l2: 0, l3: 0, l4: 0)
    static let one = Field25519(l0: 1, l1: 0, l2: 0, l3: 0, l4: 0)

    init(l0: UInt64, l1: UInt64, l2: UInt64, l3: UInt64, l4: UInt64) {
        self.l0 = l0; self.l1 = l1; self.l2 = l2; self.l3 = l3; self.l4 = l4
    }

    init(small value: UInt64) {
        precondition(value < (1 << 51))
        self.init(l0: value, l1: 0, l2: 0, l3: 0, l4: 0)
    }

    /// decodeUCoordinate da RFC 7748: 32 bytes little-endian, o bit 255 ignorado. Valor nao canonico (entre p e
    /// 2^255 - 1) entra como esta e e reduzido nas contas, como o `% p` da referencia.
    init(bytes: [UInt8]) {
        precondition(bytes.count == 32)
        func word(_ i: Int) -> UInt64 {
            var w: UInt64 = 0
            for j in 0..<8 { w |= UInt64(bytes[i * 8 + j]) << (8 * UInt64(j)) }
            return w
        }
        let w0 = word(0), w1 = word(1), w2 = word(2), w3 = word(3)
        self.init(
            l0: w0 & Self.mask,
            l1: ((w0 >> 51) | (w1 << 13)) & Self.mask,
            l2: ((w1 >> 38) | (w2 << 26)) & Self.mask,
            l3: ((w2 >> 25) | (w3 << 39)) & Self.mask,
            l4: (w3 >> 12) & Self.mask
        )
    }

    /// encodeUCoordinate: o representante canonico (0 <= x < p), 32 bytes little-endian.
    var bytes: [UInt8] {
        var t = self.carried().carried()
        // Agora 0 <= t < 2^255. Soma 19 e propaga: passa de 2^255 so quando t >= p.
        t.l0 &+= 19
        t = t.carried()
        // Soma 2^255 - 19 e descarta o bit 255: sobra t - p se t >= p, ou t se nao.
        t.l0 &+= (1 << 51) - 19
        t.l1 &+= (1 << 51) - 1
        t.l2 &+= (1 << 51) - 1
        t.l3 &+= (1 << 51) - 1
        t.l4 &+= (1 << 51) - 1
        t.l1 &+= t.l0 >> 51; t.l0 &= Self.mask
        t.l2 &+= t.l1 >> 51; t.l1 &= Self.mask
        t.l3 &+= t.l2 >> 51; t.l2 &= Self.mask
        t.l4 &+= t.l3 >> 51; t.l3 &= Self.mask
        t.l4 &= Self.mask
        let w = [t.l0 | (t.l1 << 51), (t.l1 >> 13) | (t.l2 << 38), (t.l2 >> 26) | (t.l3 << 25), (t.l3 >> 39) | (t.l4 << 12)]
        var out = [UInt8](repeating: 0, count: 32)
        for i in 0..<4 { for j in 0..<8 { out[i * 8 + j] = UInt8(truncatingIfNeeded: w[i] >> (8 * UInt64(j))) } }
        return out
    }

    /// Propaga os vai-uns: cada membro volta a ter no maximo 51 bits (mais um resto pequeno no primeiro).
    private func carried() -> Field25519 {
        var t = self
        t.l1 &+= t.l0 >> 51; t.l0 &= Self.mask
        t.l2 &+= t.l1 >> 51; t.l1 &= Self.mask
        t.l3 &+= t.l2 >> 51; t.l2 &= Self.mask
        t.l4 &+= t.l3 >> 51; t.l3 &= Self.mask
        t.l0 &+= 19 &* (t.l4 >> 51); t.l4 &= Self.mask
        return t
    }

    static func + (a: Field25519, b: Field25519) -> Field25519 {
        Field25519(l0: a.l0 &+ b.l0, l1: a.l1 &+ b.l1, l2: a.l2 &+ b.l2, l3: a.l3 &+ b.l3, l4: a.l4 &+ b.l4).carried()
    }

    /// a - b como a + 4p - b: com os dois lados propagados (membros < 2^52), nenhum membro fica negativo.
    static func - (a: Field25519, b: Field25519) -> Field25519 {
        let a = a.carried(), b = b.carried()
        return Field25519(
            l0: a.l0 &+ 0x1F_FFFF_FFFF_FFB4 &- b.l0,
            l1: a.l1 &+ 0x1F_FFFF_FFFF_FFFC &- b.l1,
            l2: a.l2 &+ 0x1F_FFFF_FFFF_FFFC &- b.l2,
            l3: a.l3 &+ 0x1F_FFFF_FFFF_FFFC &- b.l3,
            l4: a.l4 &+ 0x1F_FFFF_FFFF_FFFC &- b.l4
        ).carried()
    }

    static prefix func - (a: Field25519) -> Field25519 { .zero - a }

    static func * (x: Field25519, y: Field25519) -> Field25519 {
        let a = x.carried(), b = y.carried()
        let b1 = b.l1 &* 19, b2 = b.l2 &* 19, b3 = b.l3 &* 19, b4 = b.l4 &* 19
        var r0 = Wide(a.l0, b.l0); r0.add(a.l1, b4); r0.add(a.l2, b3); r0.add(a.l3, b2); r0.add(a.l4, b1)
        var r1 = Wide(a.l0, b.l1); r1.add(a.l1, b.l0); r1.add(a.l2, b4); r1.add(a.l3, b3); r1.add(a.l4, b2)
        var r2 = Wide(a.l0, b.l2); r2.add(a.l1, b.l1); r2.add(a.l2, b.l0); r2.add(a.l3, b4); r2.add(a.l4, b3)
        var r3 = Wide(a.l0, b.l3); r3.add(a.l1, b.l2); r3.add(a.l2, b.l1); r3.add(a.l3, b.l0); r3.add(a.l4, b4)
        var r4 = Wide(a.l0, b.l4); r4.add(a.l1, b.l3); r4.add(a.l2, b.l2); r4.add(a.l3, b.l1); r4.add(a.l4, b.l0)
        r1.add(r0.shifted51); let c0 = r0.low51
        r2.add(r1.shifted51); let c1 = r1.low51
        r3.add(r2.shifted51); let c2 = r2.low51
        r4.add(r3.shifted51); let c3 = r3.low51
        let top = r4.shifted51, c4 = r4.low51
        // r4 nao tem o fator 19 (< 2^105): top < 2^54, e 19 * top cabe em 64 bits.
        return Field25519(l0: c0 &+ 19 &* top, l1: c1, l2: c2, l3: c3, l4: c4).carried()
    }

    var squared: Field25519 { self * self }

    /// self^e, com o expoente em 32 bytes big-endian. O expoente e publico; o valor nao influencia o caminho.
    func power(_ exponentBigEndian: [UInt8]) -> Field25519 {
        var result = Field25519.one
        for byte in exponentBigEndian {
            for bit in (0..<8).reversed() {
                result = result.squared
                let product = result * self
                result = Field25519.select(result, product, (byte >> UInt8(bit)) & 1 == 1)
            }
        }
        return result
    }

    /// Inverso multiplicativo: self^(p - 2). O inverso de zero sai zero.
    var inverted: Field25519 { power(Self.pMinus2) }

    /// `b` quando `condition`, `a` quando nao, sem desvio.
    static func select(_ a: Field25519, _ b: Field25519, _ condition: Bool) -> Field25519 {
        let m = 0 &- UInt64(unsafeBitCast(condition, to: UInt8.self))
        return Field25519(
            l0: (a.l0 & ~m) | (b.l0 & m), l1: (a.l1 & ~m) | (b.l1 & m), l2: (a.l2 & ~m) | (b.l2 & m),
            l3: (a.l3 & ~m) | (b.l3 & m), l4: (a.l4 & ~m) | (b.l4 & m)
        )
    }

    /// Igualdade dos representantes canonicos, em tempo constante.
    static func equal(_ a: Field25519, _ b: Field25519) -> Bool {
        let x = a.bytes, y = b.bytes
        var diff: UInt8 = 0
        for i in 0..<32 { diff |= x[i] ^ y[i] }
        return diff == 0
    }

    static let pMinus2: [UInt8] = hex32("7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffeb")

    static func hex32(_ text: String) -> [UInt8] {
        var out = [UInt8]()
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            out.append(UInt8(text[index..<next], radix: 16)!)
            index = next
        }
        precondition(out.count == 32)
        return out
    }
}

/// Um acumulador de 128 bits (alto, baixo) para os produtos de 51 x 56 bits: o iOS 17 nao tem UInt128.
private struct Wide {
    var hi: UInt64, lo: UInt64

    init(_ a: UInt64, _ b: UInt64) {
        let p = a.multipliedFullWidth(by: b)
        hi = p.high; lo = p.low
    }

    mutating func add(_ a: UInt64, _ b: UInt64) {
        let p = a.multipliedFullWidth(by: b)
        let (sum, overflow) = lo.addingReportingOverflow(p.low)
        lo = sum
        hi = hi &+ p.high &+ (overflow ? 1 : 0)
    }

    mutating func add(_ v: UInt64) {
        let (sum, overflow) = lo.addingReportingOverflow(v)
        lo = sum
        hi = hi &+ (overflow ? 1 : 0)
    }

    var shifted51: UInt64 { (hi << 13) | (lo >> 51) }
    var low51: UInt64 { lo & ((1 << 51) - 1) }
}
