import EscaliburCore
import Foundation

/// A foto da tela inicial e do bloqueio da Escalibur Cold (NFC-FORMATO 7.4, DESIGN 5.6): o JPEG que o aparelho aceita, e
/// so ele. O app recorta, codifica e confere tudo aqui; o aparelho nao converte nada, confere byte a byte e mostra a
/// previa, e so grava com o Confirmar na tela dele.
public enum ColdPictureFormat {
    public static let width = 380
    public static let height = 520
    /// O teto do aparelho (48 KB, `storage/escalibur_imagem.py`).
    public static let maximumBytes = 49_152
    /// O que o aparelho aceita numa `EscaliburImagemEntregar` (`imagem_entregar.py`, `TETO_PARTE`).
    public static let maximumPartSize = 8000
    /// O que o app manda numa parte: 4000 B, 17 pacotes de 244 B (cerca de 0,6 s a 106 kbit/s). Metade do teto do aparelho,
    /// para uma retransmissao depois de o iPhone mexer custar pouco e o progresso andar de verdade; o formato do fio nao
    /// muda (o aparelho guarda a parte do `recebidos`, de qualquer tamanho ate o teto).
    public static let partSize = 4000
    /// As qualidades do codificador, da primeira a ultima: 85 a 50 de 5 em 5, a faixa do formato; as de baixo so para o que
    /// nao cabe nem com 50 (ruido puro, nunca uma foto de verdade), para o app nunca mandar mais que o teto.
    public static let qualities = [85, 80, 75, 70, 65, 60, 55, 50, 40, 30, 20, 10]
    /// O alvo do tamanho (29/11/2026): o tempo do toque cresce com os bytes (cerca de 6 KB/s uteis a 106 kbit/s), e o
    /// iPhone parado por mais tempo e o que derruba a entrega. Acima de `targetFloorQuality`, a qualidade so vale se a foto
    /// couber em 30 KB; no piso e abaixo, vale o teto do aparelho. Medido em 29/11 no codificador do app: as fotos de
    /// paisagem dao 11 a 32 KB ja na 85 (nada muda), as de muito detalhe passam de 40 KB e descem para 70.
    public static let targetBytes = 30_000
    public static let targetFloorQuality = 70

    /// Quantos bytes a foto pode ter na qualidade `quality`.
    public static func budget(quality: Int) -> Int { quality > targetFloorQuality ? targetBytes : maximumBytes }

    /// Quantas partes de `partSize` um JPEG de `bytes` leva.
    public static func parts(_ bytes: Int) -> Int { max(1, (bytes + partSize - 1) / partSize) }
}

/// Uma imagem em RGB de 8 bits por canal, linha a linha de cima para baixo, sem alfa.
public struct ColdPicturePixels: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let rgb: [UInt8]

    public init(width: Int, height: Int, rgb: [UInt8]) {
        precondition(width > 0 && height > 0 && rgb.count == width * height * 3, "pixels fora do tamanho")
        self.width = width
        self.height = height
        self.rgb = rgb
    }
}

/// A foto pronta para o aparelho: o JPEG conferido e o `imagem_id` (SHA-256 dele).
public struct ColdPreparedPicture: Sendable, Equatable {
    public let jpeg: [UInt8]
    public let id: [UInt8]
    /// A qualidade com que coube.
    public let quality: Int
    public var parts: Int { ColdPictureFormat.parts(jpeg.count) }
}

public enum ColdPictureError: Error, Sendable, Equatable {
    /// Os pixels nao sao 380 x 520.
    case wrongSize
    /// Nem na qualidade mais baixa coube no teto (nao acontece com foto).
    case doesNotFit
    /// O codificador gerou algo que o aparelho recusaria (nunca deveria acontecer; nada e enviado).
    case notAccepted
    /// O arquivo escolhido nao abre (formato, tamanho, ou recusado pela remontagem antes do ImageIO).
    case unreadable
}

/// Prepara a foto: codifica os 380 x 520 em JPEG baseline 4:2:0 so com o APP0 JFIF, baixando a qualidade ate caber no
/// alvo de 30 KB (sem descer do piso so por ele) e sempre nos 48 KB do aparelho, e confere o resultado com as mesmas
/// regras do firmware antes de devolver. Puro: sem ImageIO, sem arquivo.
public enum ColdPicturePreparer {
    public static func prepare(_ pixels: ColdPicturePixels) throws -> ColdPreparedPicture {
        guard pixels.width == ColdPictureFormat.width, pixels.height == ColdPictureFormat.height else { throw ColdPictureError.wrongSize }
        for quality in ColdPictureFormat.qualities {
            let jpeg = ColdJPEGEncoder.encode(pixels, quality: quality)
            guard jpeg.count <= ColdPictureFormat.budget(quality: quality) else { continue }
            guard ColdJPEGCheck.accepts(jpeg) else { throw ColdPictureError.notAccepted }
            return ColdPreparedPicture(jpeg: jpeg, id: Hash.sha256(jpeg), quality: quality)
        }
        throw ColdPictureError.doesNotFit
    }
}

// MARK: Conferencia

/// As regras do firmware (`apps/common/imagem_jpeg.py`, `conferir`), na mesma ordem, mais o teto de 48 KB: SOI; no maximo
/// um APP0 JFIF; 1 a 4 DQT de 8 bits; 1 a 8 DHT (classes 0 e 1, tabelas 0 e 1); no maximo um DRI; um SOF0 380 x 520 com 3
/// componentes (Y 2x2, 2x1 ou 1x1, Cb e Cr 1x1); um SOS (Ss 0, Se 63, Ah/Al 0); nos dados, 0xFF so como FF 00 ou, com o
/// DRI, FF D0 a FF D7; EOI nos 2 ultimos bytes. Qualquer outro segmento (EXIF, ICC, comentario, progressivo) recusa.
/// Mais as linhas Tabelas, Componentes e Reinicio do NFC-FORMATO 7.4 (28/11/2026): cada DHT (classe, Th) definida uma vez so,
/// com sobra pela desigualdade de Kraft e DC so com simbolos 0 a 11; antes do SOS, as tabelas que o SOF0 e o SOS citam ja
/// definidas; ids do SOF0 diferentes entre si e o SOS com os mesmos, na mesma ordem; com DRI de intervalo diferente de zero,
/// FF D0 a FF D7 em ordem ciclica comecando em D0.
public enum ColdJPEGCheck {
    public static func accepts(_ b: [UInt8]) -> Bool {
        let n = b.count
        guard n <= ColdPictureFormat.maximumBytes, n >= 4, b[0] == 0xFF, b[1] == 0xD8 else { return false }
        var i = 2
        var app0 = 0, dqt = 0, dht = 0, dri = 0, sof = 0
        var restart = false
        var quantIDs = Set<UInt8>(), huffmanIDs = Set<UInt8>()
        var components: [(id: UInt8, quant: UInt8)] = []
        while true {
            guard i + 4 <= n, b[i] == 0xFF else { return false }
            let marker = b[i + 1]
            let segment = Int(b[i + 2]) << 8 | Int(b[i + 3])
            guard segment >= 2, i + 2 + segment <= n else { return false }
            let p = i + 4
            let end = i + 2 + segment
            switch marker {
            case 0xE0:
                app0 += 1
                guard app0 == 1, segment >= 16, Array(b[p..<(p + 5)]) == [0x4A, 0x46, 0x49, 0x46, 0x00] else { return false }
            case 0xDB:
                dqt += 1
                guard dqt <= 4, quantization(b, p, end, ids: &quantIDs) else { return false }
            case 0xC4:
                dht += 1
                guard dht <= 8, huffman(b, p, end, ids: &huffmanIDs) else { return false }
            case 0xDD:
                dri += 1
                guard dri == 1, segment == 4 else { return false }
                restart = (Int(b[p]) << 8 | Int(b[p + 1])) != 0
            case 0xC0:
                sof += 1
                guard sof == 1, segment == 17, b[p] == 8,
                      Int(b[p + 1]) << 8 | Int(b[p + 2]) == ColdPictureFormat.height,
                      Int(b[p + 3]) << 8 | Int(b[p + 4]) == ColdPictureFormat.width,
                      b[p + 5] == 3,
                      [0x22, 0x21, 0x11].contains(b[p + 7]), b[p + 10] == 0x11, b[p + 13] == 0x11,
                      b[p + 8] <= 3, b[p + 11] <= 3, b[p + 14] <= 3,
                      Set([b[p + 6], b[p + 9], b[p + 12]]).count == 3
                else { return false }
                components = [(b[p + 6], b[p + 8]), (b[p + 9], b[p + 11]), (b[p + 12], b[p + 14])]
            case 0xDA:
                guard sof == 1, dqt > 0, dht > 0, segment == 12, b[p] == 3, b[p + 7] == 0, b[p + 8] == 63, b[p + 9] == 0 else { return false }
                // Os componentes do quadro, na ordem dele, cada um com a quantizacao e as duas tabelas de Huffman definidas.
                for (k, component) in components.enumerated() {
                    let id = b[p + 1 + 2 * k], tables = b[p + 2 + 2 * k]
                    guard id == component.id, quantIDs.contains(component.quant),
                          huffmanIDs.contains(tables >> 4), huffmanIDs.contains(0x10 | (tables & 0x0F)) else { return false }
                }
                return entropy(b, from: end, restart: restart)
            default:
                return false
            }
            i = end
        }
    }

    static func quantization(_ b: [UInt8], _ start: Int, _ end: Int, ids: inout Set<UInt8>) -> Bool {
        guard start < end else { return false }
        var p = start
        while p < end {
            guard b[p] <= 3 else { return false }
            ids.insert(b[p])
            p += 65
        }
        return p == end
    }

    /// `ids`: classe e numero de cada tabela (0x00, 0x01, 0x10, 0x11).
    static func huffman(_ b: [UInt8], _ start: Int, _ end: Int, ids: inout Set<UInt8>) -> Bool {
        guard start < end else { return false }
        var p = start
        while p < end {
            guard p + 17 <= end else { return false }
            let tc = b[p] >> 4, th = b[p] & 0x0F
            guard tc <= 1, th <= 1 else { return false }
            let counts = b[(p + 1)..<(p + 17)].map(Int.init)
            let k = counts.reduce(0, +)
            guard k > 0, k <= (tc == 0 ? 12 : 162), p + 17 + k <= end else { return false }
            // Uma tabela possivel: em cada tamanho cabem os codigos que sobraram, e sobra sempre o codigo de uns (T.81, C).
            var code = 0
            for (index, count) in counts.enumerated() {
                code += count
                guard code < 1 << (index + 1) else { return false }
                code <<= 1
            }
            let values = b[(p + 17)..<(p + 17 + k)]
            guard tc == 1 || values.allSatisfy({ $0 <= 11 }) else { return false }
            // A mesma (classe, Th) de novo, no mesmo DHT ou em outro: recusa.
            guard ids.insert(b[p]).inserted else { return false }
            p += 17 + k
        }
        return p == end
    }

    static func entropy(_ b: [UInt8], from start: Int, restart: Bool) -> Bool {
        let n = b.count
        guard n - start >= 2, b[n - 2] == 0xFF, b[n - 1] == 0xD9 else { return false }
        let last = n - 2
        var j = start
        var next: UInt8 = 0xD0
        while j < last {
            if b[j] == 0xFF {
                guard j + 1 < last else { return false }
                let c = b[j + 1]
                if c != 0x00 {
                    guard restart, c == next else { return false }
                    next = next == 0xD7 ? 0xD0 : next + 1
                }
                j += 2
            } else {
                j += 1
            }
        }
        return true
    }
}

// MARK: Codificador

/// JPEG baseline (T.81) com as tabelas de Huffman e de quantizacao do anexo K, quantizacao do IJG por qualidade, cor
/// YCbCr do JFIF, Y 2x2 e Cb e Cr 1x1 (MCU de 16 x 16), sem intervalo de reinicio. Sai SOI, APP0 JFIF, 2 DQT, SOF0, 4 DHT,
/// SOS, os dados e EOI: nada de EXIF, ICC ou comentario, porque nada disso e escrito. Deterministico: a mesma imagem na
/// mesma qualidade da sempre os mesmos bytes (e o mesmo `imagem_id`, para a retomada).
enum ColdJPEGEncoder {
    static func encode(_ pixels: ColdPicturePixels, quality: Int) -> [UInt8] {
        let luma = quantizationTable(baseLuminance, quality: quality)
        let chroma = quantizationTable(baseChrominance, quality: quality)
        var out: [UInt8] = [0xFF, 0xD8]
        // APP0 JFIF 1.01, sem unidade, densidade 1:1, sem miniatura.
        out += [0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00]
        for (id, table) in [(UInt8(0), luma), (UInt8(1), chroma)] {
            out += [0xFF, 0xDB, 0x00, 0x43, id]
            out += zigzag.map { UInt8(table[$0]) }
        }
        let w = pixels.width, h = pixels.height
        out += [0xFF, 0xC0, 0x00, 0x11, 0x08, UInt8(h >> 8), UInt8(h & 0xFF), UInt8(w >> 8), UInt8(w & 0xFF), 0x03,
                0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01]
        for (spec, table) in [(UInt8(0x00), dcLuminance), (0x10, acLuminance), (0x01, dcChrominance), (0x11, acChrominance)] {
            let length = 2 + 1 + 16 + table.values.count
            out += [0xFF, 0xC4, UInt8(length >> 8), UInt8(length & 0xFF), spec] + table.bits + table.values
        }
        out += [0xFF, 0xDA, 0x00, 0x0C, 0x03, 0x01, 0x00, 0x02, 0x11, 0x03, 0x11, 0x00, 0x3F, 0x00]
        out += scan(pixels, luma: luma, chroma: chroma)
        out += [0xFF, 0xD9]
        return out
    }

    // MARK: Varredura

    private static func scan(_ pixels: ColdPicturePixels, luma: [Int], chroma: [Int]) -> [UInt8] {
        let w = pixels.width, h = pixels.height
        let rgb = pixels.rgb
        // A imagem inteira em Y, Cb e Cr (com o -128 do nivel ja aplicado), uma vez.
        var y = [Float](repeating: 0, count: w * h), cb = y, cr = y
        for i in 0..<(w * h) {
            let r = Float(rgb[3 * i]), g = Float(rgb[3 * i + 1]), b = Float(rgb[3 * i + 2])
            y[i] = 0.299 * r + 0.587 * g + 0.114 * b - 128
            cb[i] = -0.168736 * r - 0.331264 * g + 0.5 * b
            cr[i] = 0.5 * r - 0.418688 * g - 0.081312 * b
        }
        let lumaDivisors = luma.map { 1 / Float($0) }, chromaDivisors = chroma.map { 1 / Float($0) }
        let lumaDC = codes(dcLuminance), lumaAC = codes(acLuminance), chromaDC = codes(dcChrominance), chromaAC = codes(acChrominance)
        var writer = BitWriter()
        var previous = (y: 0, cb: 0, cr: 0)
        var block = [Float](repeating: 0, count: 64)
        // A borda que passa da imagem repete o ultimo pixel (380 e 520 nao sao multiplos de 16).
        func at(_ x: Int, _ yy: Int) -> Int { min(yy, h - 1) * w + min(x, w - 1) }
        for my in stride(from: 0, to: h, by: 16) {
            for mx in stride(from: 0, to: w, by: 16) {
                for (bx, by) in [(0, 0), (8, 0), (0, 8), (8, 8)] {
                    for row in 0..<8 {
                        for col in 0..<8 { block[row * 8 + col] = y[at(mx + bx + col, my + by + row)] }
                    }
                    previous.y = encodeBlock(block, divisors: lumaDivisors, previousDC: previous.y, dc: lumaDC, ac: lumaAC, writer: &writer)
                }
                for plane in 0..<2 {
                    let source = plane == 0 ? cb : cr
                    for row in 0..<8 {
                        for col in 0..<8 {
                            let x0 = mx + 2 * col, y0 = my + 2 * row
                            block[row * 8 + col] = 0.25 * (source[at(x0, y0)] + source[at(x0 + 1, y0)] + source[at(x0, y0 + 1)] + source[at(x0 + 1, y0 + 1)])
                        }
                    }
                    if plane == 0 {
                        previous.cb = encodeBlock(block, divisors: chromaDivisors, previousDC: previous.cb, dc: chromaDC, ac: chromaAC, writer: &writer)
                    } else {
                        previous.cr = encodeBlock(block, divisors: chromaDivisors, previousDC: previous.cr, dc: chromaDC, ac: chromaAC, writer: &writer)
                    }
                }
            }
        }
        writer.flush()
        return writer.bytes
    }

    /// DCT, quantizacao e Huffman de um bloco; devolve o DC quantizado (o proximo bloco do componente codifica a diferenca).
    private static func encodeBlock(_ block: [Float], divisors table: [Float], previousDC: Int,
                                    dc: [(code: UInt32, length: Int)], ac: [(code: UInt32, length: Int)], writer: inout BitWriter) -> Int {
        let coefficients = dct(block)
        var quantized = [Int](repeating: 0, count: 64)
        for k in 0..<64 {
            let natural = zigzag[k]
            quantized[k] = Int((coefficients[natural] * table[natural]).rounded())
        }
        let difference = quantized[0] - previousDC
        let category = bitLength(difference)
        writer.write(dc[category].code, dc[category].length)
        if category > 0 { writer.write(amplitude(difference, category), category) }
        var run = 0
        for k in 1..<64 {
            let value = quantized[k]
            if value == 0 {
                run += 1
                continue
            }
            while run > 15 {
                writer.write(ac[0xF0].code, ac[0xF0].length)
                run -= 16
            }
            let size = bitLength(value)
            let symbol = run << 4 | size
            writer.write(ac[symbol].code, ac[symbol].length)
            writer.write(amplitude(value, size), size)
            run = 0
        }
        if run > 0 { writer.write(ac[0x00].code, ac[0x00].length) }
        return quantized[0]
    }

    /// A DCT 8 x 8 separavel: F = C f Ct, com C[u][x] = c(u)/2 cos((2x+1)u pi/16).
    private static func dct(_ f: [Float]) -> [Float] {
        var temp = [Float](repeating: 0, count: 64)
        for u in 0..<8 {
            for x in 0..<8 {
                var sum: Float = 0
                for y in 0..<8 { sum += cosines[u * 8 + y] * f[y * 8 + x] }
                temp[u * 8 + x] = sum
            }
        }
        var out = [Float](repeating: 0, count: 64)
        for u in 0..<8 {
            for v in 0..<8 {
                var sum: Float = 0
                for x in 0..<8 { sum += temp[u * 8 + x] * cosines[v * 8 + x] }
                out[u * 8 + v] = sum
            }
        }
        return out
    }

    private static let cosines: [Float] = (0..<64).map { index in
        let u = index / 8, x = index % 8
        let scale = u == 0 ? 1 / 2.0.squareRoot() : 1
        return Float(scale / 2 * cos(Double(2 * x + 1) * Double(u) * Double.pi / 16))
    }

    private static func bitLength(_ value: Int) -> Int {
        var v = abs(value), n = 0
        while v > 0 { n += 1; v >>= 1 }
        return n
    }

    /// Os bits do valor (T.81, F.1.2.1): o proprio valor se positivo; se negativo, valor - 1 nos `size` bits de baixo.
    private static func amplitude(_ value: Int, _ size: Int) -> UInt32 {
        UInt32(truncatingIfNeeded: (value < 0 ? value - 1 : value) & ((1 << size) - 1))
    }

    // MARK: Tabelas (T.81, anexo K)

    /// A ordem em zigue-zague: o k-esimo coeficiente da varredura e o `zigzag[k]` da ordem natural.
    static let zigzag: [Int] = [
        0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
        35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
    ]

    static let baseLuminance: [Int] = [
        16, 11, 10, 16, 24, 40, 51, 61, 12, 12, 14, 19, 26, 58, 60, 55, 14, 13, 16, 24, 40, 57, 69, 56, 14, 17, 22, 29, 51, 87, 80, 62,
        18, 22, 37, 56, 68, 109, 103, 77, 24, 35, 55, 64, 81, 104, 113, 92, 49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99,
    ]

    static let baseChrominance: [Int] = [
        17, 18, 24, 47, 99, 99, 99, 99, 18, 21, 26, 66, 99, 99, 99, 99, 24, 26, 56, 99, 99, 99, 99, 99, 47, 66, 99, 99, 99, 99, 99, 99,
    ] + [Int](repeating: 99, count: 32)

    /// A escala do IJG (`jpeg_quality_scaling`): abaixo de 50, 5000/q; dali para cima, 200 - 2q; cada valor de 1 a 255.
    static func quantizationTable(_ base: [Int], quality: Int) -> [Int] {
        let q = min(max(quality, 1), 100)
        let scale = q < 50 ? 5000 / q : 200 - 2 * q
        return base.map { min(max(($0 * scale + 50) / 100, 1), 255) }
    }

    struct HuffmanSpec {
        let bits: [UInt8]
        let values: [UInt8]
    }

    static let dcLuminance = HuffmanSpec(bits: [0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0], values: Array(0...11))
    static let dcChrominance = HuffmanSpec(bits: [0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0], values: Array(0...11))
    static let acLuminance = HuffmanSpec(bits: [0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7D], values: [
        0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
        0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xA1, 0x08, 0x23, 0x42, 0xB1, 0xC1, 0x15, 0x52, 0xD1, 0xF0,
        0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0A, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x25, 0x26, 0x27, 0x28,
        0x29, 0x2A, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
        0x4A, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
        0x6A, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7A, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
        0x8A, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9A, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7,
        0xA8, 0xA9, 0xAA, 0xB2, 0xB3, 0xB4, 0xB5, 0xB6, 0xB7, 0xB8, 0xB9, 0xBA, 0xC2, 0xC3, 0xC4, 0xC5,
        0xC6, 0xC7, 0xC8, 0xC9, 0xCA, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, 0xD8, 0xD9, 0xDA, 0xE1, 0xE2,
        0xE3, 0xE4, 0xE5, 0xE6, 0xE7, 0xE8, 0xE9, 0xEA, 0xF1, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6, 0xF7, 0xF8,
        0xF9, 0xFA,
    ])
    static let acChrominance = HuffmanSpec(bits: [0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77], values: [
        0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71,
        0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xA1, 0xB1, 0xC1, 0x09, 0x23, 0x33, 0x52, 0xF0,
        0x15, 0x62, 0x72, 0xD1, 0x0A, 0x16, 0x24, 0x34, 0xE1, 0x25, 0xF1, 0x17, 0x18, 0x19, 0x1A, 0x26,
        0x27, 0x28, 0x29, 0x2A, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
        0x49, 0x4A, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68,
        0x69, 0x6A, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7A, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
        0x88, 0x89, 0x8A, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9A, 0xA2, 0xA3, 0xA4, 0xA5,
        0xA6, 0xA7, 0xA8, 0xA9, 0xAA, 0xB2, 0xB3, 0xB4, 0xB5, 0xB6, 0xB7, 0xB8, 0xB9, 0xBA, 0xC2, 0xC3,
        0xC4, 0xC5, 0xC6, 0xC7, 0xC8, 0xC9, 0xCA, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, 0xD8, 0xD9, 0xDA,
        0xE2, 0xE3, 0xE4, 0xE5, 0xE6, 0xE7, 0xE8, 0xE9, 0xEA, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6, 0xF7, 0xF8,
        0xF9, 0xFA,
    ])

    /// O codigo e o tamanho de cada simbolo (T.81, C.2): por tamanho, em ordem, somando 1; a cada tamanho novo, um bit a mais.
    static func codes(_ spec: HuffmanSpec) -> [(code: UInt32, length: Int)] {
        var table = [(code: UInt32, length: Int)](repeating: (0, 0), count: 256)
        var code: UInt32 = 0
        var index = 0
        for length in 1...16 {
            for _ in 0..<Int(spec.bits[length - 1]) {
                table[Int(spec.values[index])] = (code, length)
                code += 1
                index += 1
            }
            code <<= 1
        }
        return table
    }

    /// Os bits da varredura, do mais alto para o mais baixo, com o 00 depois de cada FF; o fim completa com uns.
    struct BitWriter {
        private(set) var bytes: [UInt8] = []
        private var buffer: UInt32 = 0
        private var count = 0

        init() { bytes.reserveCapacity(64 * 1024) }

        mutating func write(_ value: UInt32, _ length: Int) {
            guard length > 0 else { return }
            buffer = buffer << UInt32(length) | (value & (UInt32(1) << UInt32(length) &- 1))
            count += length
            while count >= 8 {
                let byte = UInt8(truncatingIfNeeded: buffer >> UInt32(count - 8))
                bytes.append(byte)
                if byte == 0xFF { bytes.append(0x00) }
                count -= 8
            }
            buffer &= (UInt32(1) << UInt32(count)) &- 1
        }

        mutating func flush() {
            let pad = (8 - count % 8) % 8
            if pad > 0 { write((UInt32(1) << UInt32(pad)) - 1, pad) }
        }
    }
}
