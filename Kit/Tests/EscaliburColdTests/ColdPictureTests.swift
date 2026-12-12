@testable import EscaliburCold
import EscaliburCore
import Foundation
import Testing
#if canImport(Darwin)
import CoreGraphics
import ImageIO
#endif

/// A foto da tela inicial (NFC-FORMATO 7.4, DESIGN 5.6): o preparador (tamanho, dimensao, sem metadados, teto com ruido), a
/// conferencia igual a do firmware (com a foto de fabrica do firmware como vetor, quando o repositorio esta nesta maquina),
/// as mensagens e a entrega em partes com retomada contra um aparelho de mentira que segue o `imagem_entregar.py`.
///
/// `.serialized`: o codificador em Swift, compilado em depuracao, leva dezenas de segundos de CPU por foto, sem nenhum ponto
/// de suspensao. Com os testes desta suite em paralelo, nove deles ocupavam quase todas as threads do pool cooperativo por
/// cerca de um minuto, e os testes assincronos do resto do pacote ficavam parados na fila (os que conferem a validade de
/// uma cotacao de 60 s venciam: amostrado com `sample` em 08/12/2026). Um de cada vez, a suite ocupa uma thread so. As duas
/// fotos que varios testes usam sao preparadas uma vez (`fotoDoDegrade`, `fotoDoRuido`).
@Suite("Carteira fria: foto da tela inicial", .serialized)
struct ColdPictureTests {
    // MARK: Imagens de teste

    /// O degrade e o ruido ja preparados, uma vez para a suite inteira (o preparador e deterministico, conferido em
    /// `preparador`).
    static let fotoDoDegrade = Result { try ColdPicturePreparer.prepare(degrade()) }
    static let fotoDoRuido = Result { try ColdPicturePreparer.prepare(ruido()) }

    /// Um degrade com formas, como uma foto lisa.
    static func degrade() -> ColdPicturePixels {
        let w = ColdPictureFormat.width, h = ColdPictureFormat.height
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 3
                let dx = Double(x - 190), dy = Double(y - 260)
                let anel = (dx * dx + dy * dy).squareRoot().truncatingRemainder(dividingBy: 60) < 30
                rgb[i] = UInt8(x * 255 / (w - 1))
                rgb[i + 1] = UInt8(y * 255 / (h - 1))
                rgb[i + 2] = anel ? 220 : 40
            }
        }
        return ColdPicturePixels(width: w, height: h, rgb: rgb)
    }

    /// Ruido puro (o pior caso do codificador), com semente fixa.
    static func ruido(semente: UInt64 = 0x5EED) -> ColdPicturePixels {
        var estado = semente
        let n = ColdPictureFormat.width * ColdPictureFormat.height * 3
        var rgb = [UInt8](repeating: 0, count: n)
        for i in 0..<n {
            estado = estado &* 6364136223846793005 &+ 1442695040888963407
            rgb[i] = UInt8(truncatingIfNeeded: estado >> 56)
        }
        return ColdPicturePixels(width: ColdPictureFormat.width, height: ColdPictureFormat.height, rgb: rgb)
    }

    /// Os marcadores dos segmentos ate o SOS, na ordem.
    static func marcadores(_ jpeg: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var i = 2
        while i + 4 <= jpeg.count, jpeg[i] == 0xFF {
            out.append(jpeg[i + 1])
            if jpeg[i + 1] == 0xDA { break }
            i += 2 + (Int(jpeg[i + 2]) << 8 | Int(jpeg[i + 3]))
        }
        return out
    }

    /// Os segmentos inteiros (marcador, tamanho e conteudo) de um tipo.
    static func segmentos(_ jpeg: [UInt8], _ marcador: UInt8) -> [[UInt8]] {
        var out: [[UInt8]] = []
        var i = 2
        while i + 4 <= jpeg.count, jpeg[i] == 0xFF {
            let tamanho = Int(jpeg[i + 2]) << 8 | Int(jpeg[i + 3])
            if jpeg[i + 1] == marcador { out.append(Array(jpeg[i..<(i + 2 + tamanho)])) }
            if jpeg[i + 1] == 0xDA { break }
            i += 2 + tamanho
        }
        return out
    }

    /// A foto de fabrica do firmware (PIL, qualidade 95, 48.682 B), o JPEG que o `teste_imagem.py` entrega ao emulador.
    static var aurora: [UInt8]? {
        let caminho = ProcessInfo.processInfo.environment["ESCALIBUR_COLD_AURORA"]
            ?? NSHomeDirectory() + "/projects/escalibur-cold/firmware-palavras-ver/core/embed/rust/src/ui/layout_eckhart/res/escalibur/wallpapers/aurora.jpg"
        return FileManager.default.contents(atPath: caminho).map { [UInt8]($0) }
    }

    // MARK: Codificador e conferencia

    @Test("as tabelas do anexo K: 12 e 162 simbolos, e os codigos conhecidos")
    func tabelas() {
        let e = ColdJPEGEncoder.self
        #expect(e.dcLuminance.values.count == 12 && e.dcLuminance.bits.reduce(0) { $0 + Int($1) } == 12)
        #expect(e.dcChrominance.values.count == 12 && e.dcChrominance.bits.reduce(0) { $0 + Int($1) } == 12)
        #expect(e.acLuminance.values.count == 162 && e.acLuminance.bits.reduce(0) { $0 + Int($1) } == 162)
        #expect(e.acChrominance.values.count == 162 && e.acChrominance.bits.reduce(0) { $0 + Int($1) } == 162)
        let dc = e.codes(e.dcLuminance), ac = e.codes(e.acLuminance)
        #expect(dc[0].code == 0b00 && dc[0].length == 2)
        #expect(dc[1].code == 0b010 && dc[1].length == 3)
        #expect(ac[0x00].code == 0b1010 && ac[0x00].length == 4)
        #expect(ac[0xF0].code == 0b1111_1111_001 && ac[0xF0].length == 11)
        #expect(ac[0x01].code == 0b00 && ac[0x01].length == 2)
        #expect(Set(e.zigzag) == Set(0..<64))
        #expect(e.quantizationTable(e.baseLuminance, quality: 50) == e.baseLuminance)
    }

    @Test("as mesmas tabelas da foto de fabrica do firmware (DHT iguais, DQT iguais na qualidade 95)")
    func igualAFotoDeFabrica() throws {
        guard let aurora = Self.aurora else { return }
        let nosso = ColdJPEGEncoder.encode(Self.degrade(), quality: 95)
        #expect(Self.segmentos(nosso, 0xC4) == Self.segmentos(aurora, 0xC4))
        #expect(Self.segmentos(nosso, 0xDB) == Self.segmentos(aurora, 0xDB))
        #expect(Self.segmentos(nosso, 0xC0) == Self.segmentos(aurora, 0xC0))
        #expect(Self.segmentos(nosso, 0xDA) == Self.segmentos(aurora, 0xDA))
    }

    @Test("a conferencia aceita a foto de fabrica e recusa o que o firmware recusa")
    func conferenciaComOVetorDoFirmware() throws {
        guard let aurora = Self.aurora else { return }
        #expect(aurora.count == 48_682)
        #expect(ColdJPEGCheck.accepts(aurora))
        // Os dois do teste_imagem.py: EXIF na frente e progressivo.
        let exif: [UInt8] = [0xFF, 0xE1, 0x00, 0x0E] + Array("Exif".utf8) + [0, 0] + [UInt8](repeating: 0, count: 6)
        #expect(!ColdJPEGCheck.accepts(Array(aurora[..<2]) + exif + Array(aurora[2...])))
        let sof = try #require(aurora.firstRange(of: [0xFF, 0xC0]))
        var progressivo = aurora
        progressivo[sof.lowerBound + 1] = 0xC2
        #expect(!ColdJPEGCheck.accepts(progressivo))
        // Comentario, byte depois do EOI, outro tamanho, perfil de cor (APP2), segundo APP0.
        let comentario: [UInt8] = [0xFF, 0xFE, 0x00, 0x04, 0x41, 0x42]
        #expect(!ColdJPEGCheck.accepts(Array(aurora[..<20]) + comentario + Array(aurora[20...])))
        #expect(!ColdJPEGCheck.accepts(aurora + [0x00]))
        var outroTamanho = aurora
        outroTamanho[sof.lowerBound + 8] = 0x7D
        #expect(!ColdJPEGCheck.accepts(outroTamanho))
        let icc: [UInt8] = [0xFF, 0xE2, 0x00, 0x04, 0x00, 0x00]
        #expect(!ColdJPEGCheck.accepts(Array(aurora[..<20]) + icc + Array(aurora[20...])))
        #expect(!ColdJPEGCheck.accepts(Array(aurora[..<20]) + Array(aurora[2..<20]) + Array(aurora[20...])))
        // Um marcador no meio dos dados.
        var marcado = aurora
        marcado[aurora.count - 100] = 0xFF
        marcado[aurora.count - 99] = 0xC4
        #expect(!ColdJPEGCheck.accepts(marcado))
    }

    @Test("o preparador: 380 x 520, baseline 4:2:0, so o APP0, ate 48 KB, conferido e com o SHA-256 como id")
    func preparador() throws {
        let foto = try Self.fotoDoDegrade.get()
        #expect(foto.jpeg.count <= ColdPictureFormat.maximumBytes)
        #expect(foto.quality == 85)
        #expect(foto.id == Hash.sha256(foto.jpeg))
        #expect(ColdJPEGCheck.accepts(foto.jpeg))
        #expect(Self.marcadores(foto.jpeg) == [0xE0, 0xDB, 0xDB, 0xC0, 0xC4, 0xC4, 0xC4, 0xC4, 0xDA])
        let app0 = try #require(Self.segmentos(foto.jpeg, 0xE0).first)
        #expect(app0 == [0xFF, 0xE0, 0x00, 0x10] + Array("JFIF".utf8) + [0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00])
        let sof = try #require(Self.segmentos(foto.jpeg, 0xC0).first)
        #expect(sof == [0xFF, 0xC0, 0x00, 0x11, 0x08, 0x02, 0x08, 0x01, 0x7C, 0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01])
        #expect(Array(foto.jpeg.suffix(2)) == [0xFF, 0xD9])
        // Sem nada de metadado em lugar nenhum do arquivo.
        #expect(foto.jpeg.firstRange(of: Array("Exif".utf8)) == nil)
        #expect(foto.jpeg.firstRange(of: [0xFF, 0xE1]) == nil && foto.jpeg.firstRange(of: [0xFF, 0xE2]) == nil)
        #expect(foto.jpeg.firstRange(of: [0xFF, 0xFE]) == nil)
        // Deterministico: a mesma imagem da o mesmo id (a retomada depende disso).
        #expect(try ColdPicturePreparer.prepare(Self.degrade()) == foto)
        #expect(foto.parts == ColdPictureFormat.parts(foto.jpeg.count))
        // Para conferir fora do Swift (o `imagem_jpeg.py` do firmware): a pasta onde gravar a foto e a do ruido.
        if let pasta = ProcessInfo.processInfo.environment["ESCALIBUR_COLD_FOTO_SAIDA"] {
            try Data(foto.jpeg).write(to: URL(fileURLWithPath: pasta).appendingPathComponent("degrade.jpg"))
            try Data(try ColdPicturePreparer.prepare(Self.ruido()).jpeg).write(to: URL(fileURLWithPath: pasta).appendingPathComponent("ruido.jpg"))
        }
    }

    @Test("as regras novas do firmware: tabelas usadas existem, SOS com os componentes do SOF0, DHT possivel")
    func tabelasReferenciadas() throws {
        let jpeg = try Self.fotoDoDegrade.get().jpeg
        #expect(ColdJPEGCheck.accepts(jpeg))
        let sos = try #require(jpeg.firstRange(of: [0xFF, 0xDA, 0x00, 0x0C]))
        let sof = try #require(jpeg.firstRange(of: [0xFF, 0xC0, 0x00, 0x11]))
        let dht = try #require(jpeg.firstRange(of: [0xFF, 0xC4]))
        // O SOS com outro id de componente, e com os ids trocados de ordem.
        var outroID = jpeg
        outroID[sos.lowerBound + 5] = 0x07
        #expect(!ColdJPEGCheck.accepts(outroID))
        var trocados = jpeg
        trocados.swapAt(sos.lowerBound + 7, sos.lowerBound + 9)
        trocados.swapAt(sos.lowerBound + 8, sos.lowerBound + 10)
        #expect(!ColdJPEGCheck.accepts(trocados))
        // O SOF0 pedindo a quantizacao 2, que nao existe. As tabelas 1 de Huffman (as de croma) existem: a luma pode usa-las.
        var semQuantizacao = jpeg
        semQuantizacao[sof.lowerBound + 10 + 2] = 0x02
        #expect(!ColdJPEGCheck.accepts(semQuantizacao))
        var semHuffman = jpeg
        semHuffman[sos.lowerBound + 6] = 0x11
        #expect(ColdJPEGCheck.accepts(semHuffman))
        // Uma DHT impossivel com os mesmos 12 simbolos: dois codigos de 1 bit nao deixam o codigo de uns.
        var impossivel = jpeg
        impossivel[dht.lowerBound + 5] = 2
        impossivel[dht.lowerBound + 6] = 0
        impossivel[dht.lowerBound + 7] = 4
        #expect(!ColdJPEGCheck.accepts(impossivel))
        // A mesma DHT (classe 0, Th 0) duas vezes.
        let primeiraDHT = try #require(Self.segmentos(jpeg, 0xC4).first)
        #expect(!ColdJPEGCheck.accepts(Array(jpeg[..<dht.lowerBound]) + primeiraDHT + Array(jpeg[dht.lowerBound...])))
        // DC com simbolo 12.
        var dc12 = jpeg
        dc12[dht.lowerBound + 4 + 17 + 11] = 12
        #expect(!ColdJPEGCheck.accepts(dc12))
        // Marcadores de reinicio: so com DRI de intervalo diferente de zero, e em ordem ciclica desde D0.
        let dri: [UInt8] = [0xFF, 0xDD, 0x00, 0x04, 0x00, 0x10]
        func comReinicio(_ dri: [UInt8], _ marcadores: [UInt8]) -> [UInt8] {
            var dados = Array(jpeg[(sos.lowerBound + 14)..<(jpeg.count - 2)])
            for (k, m) in marcadores.enumerated() {
                // Fora de um FF 00 dos dados.
                var at = 100 * (k + 1)
                while dados[at - 1] == 0xFF { at += 1 }
                dados.insert(contentsOf: [0xFF, m], at: at)
            }
            return Array(jpeg[..<sos.lowerBound]) + dri + Array(jpeg[sos.lowerBound..<(sos.lowerBound + 14)]) + dados + [0xFF, 0xD9]
        }
        #expect(ColdJPEGCheck.accepts(comReinicio(dri, [0xD0, 0xD1, 0xD2])))
        #expect(!ColdJPEGCheck.accepts(comReinicio(dri, [0xD0, 0xD2])))
        #expect(!ColdJPEGCheck.accepts(comReinicio(dri, [0xD1])))
        #expect(!ColdJPEGCheck.accepts(comReinicio([0xFF, 0xDD, 0x00, 0x04, 0x00, 0x00], [0xD0])))
        #expect(!ColdJPEGCheck.accepts(comReinicio([], [0xD0])))
        // Dois componentes com o mesmo id no SOF0.
        var repetido = jpeg
        repetido[sof.lowerBound + 13] = 0x01
        #expect(!ColdJPEGCheck.accepts(repetido))
    }

    @Test("ruido puro: a qualidade desce ate caber, e nunca passa do teto")
    func ruidoCabeNoTeto() throws {
        let foto = try Self.fotoDoRuido.get()
        #expect(foto.jpeg.count <= ColdPictureFormat.maximumBytes)
        #expect(foto.quality < 85)
        #expect(ColdJPEGCheck.accepts(foto.jpeg))
        // Nas qualidades acima da escolhida, o ruido nao cabia no que cada uma aceita.
        let acima = try #require(ColdPictureFormat.qualities.last { $0 > foto.quality })
        #expect(ColdJPEGEncoder.encode(Self.ruido(), quality: acima).count > ColdPictureFormat.budget(quality: acima))
    }

    /// Uma foto de muito detalhe: ondas finas com um pouco de ruido (passa de 30 KB na qualidade 85, cabe em 48 KB).
    static func detalhe() -> ColdPicturePixels {
        let w = ColdPictureFormat.width, h = ColdPictureFormat.height
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        var estado: UInt64 = 0xD37A
        for y in 0..<h {
            for x in 0..<w {
                estado = estado &* 6364136223846793005 &+ 1442695040888963407
                let r = Double(estado >> 59)
                let v = 128 + 70 * sin(Double(x) * 0.9 + Double(y) * 0.35) + 30 * sin(Double(y) * 1.7) + r
                let i = (y * w + x) * 3
                rgb[i] = UInt8(max(0, min(255, v)))
                rgb[i + 1] = UInt8(max(0, min(255, 255 - v)))
                rgb[i + 2] = UInt8(max(0, min(255, v * 0.6 + 40)))
            }
        }
        return ColdPicturePixels(width: w, height: h, rgb: rgb)
    }

    @Test("o alvo de 30 KB: acima da qualidade 70 so se couber nele; no piso, vale o teto de 48 KB")
    func alvoDoTamanho() throws {
        #expect(ColdPictureFormat.budget(quality: 85) == 30_000 && ColdPictureFormat.budget(quality: 75) == 30_000)
        #expect(ColdPictureFormat.budget(quality: 70) == ColdPictureFormat.maximumBytes)
        for pixels in [Self.degrade(), Self.detalhe(), Self.ruido()] {
            let foto = try ColdPicturePreparer.prepare(pixels)
            #expect(foto.jpeg.count <= ColdPictureFormat.budget(quality: foto.quality))
            #expect(foto.jpeg.count <= ColdPictureFormat.targetBytes || foto.quality <= ColdPictureFormat.targetFloorQuality)
            // A mais alta que cabe: cada uma acima dela passou do que aceitava.
            for q in ColdPictureFormat.qualities where q > foto.quality {
                #expect(ColdJPEGEncoder.encode(pixels, quality: q).count > ColdPictureFormat.budget(quality: q))
            }
        }
        // A de detalhe passava de 30 KB na 85: agora desce, e fica com no maximo a qualidade do piso ou o alvo.
        #expect(ColdJPEGEncoder.encode(Self.detalhe(), quality: 85).count > ColdPictureFormat.targetBytes)
        #expect(try ColdPicturePreparer.prepare(Self.detalhe()).quality < 85)
    }

    @Test("outro tamanho de pixels e recusado antes de codificar")
    func outroTamanho() {
        let pequena = ColdPicturePixels(width: 4, height: 4, rgb: [UInt8](repeating: 9, count: 48))
        #expect(throws: ColdPictureError.wrongSize) { try ColdPicturePreparer.prepare(pequena) }
    }

    #if canImport(Darwin)
    @Test("o JPEG gerado abre no ImageIO com 380 x 520 e as cores do original")
    func abreNoImageIO() throws {
        let original = Self.degrade()
        let foto = try ColdPicturePreparer.prepare(original)
        let fonte = try #require(CGImageSourceCreateWithData(Data(foto.jpeg) as CFData, nil))
        #expect(CGImageSourceGetType(fonte) as String? == "public.jpeg")
        let imagem = try #require(CGImageSourceCreateImageAtIndex(fonte, 0, nil))
        #expect(imagem.width == 380 && imagem.height == 520)
        let contexto = try #require(ColdPictureSource.bitmap(width: 380, height: 520))
        contexto.draw(imagem, in: CGRect(x: 0, y: 0, width: 380, height: 520))
        let lido = try ColdPictureSource.pixels(contexto, width: 380, height: 520)
        // A luma e o que o 4:2:0 preserva; os aneis azuis de borda dura sobre o degrade sao o pior caso do croma reduzido.
        var erroLuma = 0.0, erroRGB = 0.0
        func luma(_ p: [UInt8], _ i: Int) -> Double { 0.299 * Double(p[3 * i]) + 0.587 * Double(p[3 * i + 1]) + 0.114 * Double(p[3 * i + 2]) }
        for i in 0..<(380 * 520) {
            let d = luma(original.rgb, i) - luma(lido.rgb, i)
            erroLuma += d * d
            for c in 0..<3 {
                let e = Double(original.rgb[3 * i + c]) - Double(lido.rgb[3 * i + c])
                erroRGB += e * e
            }
        }
        let psnrLuma = 10 * log10(255 * 255 / (erroLuma / Double(380 * 520)))
        let psnrRGB = 10 * log10(255 * 255 / (erroRGB / Double(original.rgb.count)))
        #expect(psnrLuma > 36, "PSNR da luma \(psnrLuma)")
        #expect(psnrRGB > 26, "PSNR em RGB \(psnrRGB)")
    }
    #endif

    // MARK: Recorte

    @Test("o recorte: preenche na proporcao 380:520, centrado, e nunca sai da foto")
    func recorte() {
        // Paisagem 4000 x 3000: a altura inteira, a largura de 3000 * 380/520.
        var janela = ColdPictureCrop.centered.window(width: 4000, height: 3000)
        #expect(abs(janela.height - 3000) < 1e-9 && abs(janela.width - 3000 * 380 / 520) < 1e-9)
        #expect(abs(janela.x - (4000 - janela.width) / 2) < 1e-9 && janela.y == 0)
        // Retrato estreito: a largura inteira.
        janela = ColdPictureCrop.centered.window(width: 1000, height: 3000)
        #expect(janela.width == 1000 && abs(janela.height - 1000 * 520 / 380) < 1e-9)
        // Zoom 2 no canto: a janela encosta na borda e nao passa.
        janela = ColdPictureCrop(zoom: 2, centerX: 0, centerY: 1).window(width: 4000, height: 3000)
        #expect(janela.x == 0 && abs(janela.y + janela.height - 3000) < 1e-9 && abs(janela.height - 1500) < 1e-9)
        // Zoom fora da faixa fica entre 1 e 4; valores invalidos voltam ao centro.
        #expect(ColdPictureCrop(zoom: 10, centerX: 0.5, centerY: 0.5).clamped(width: 4000, height: 3000).zoom == 4)
        #expect(ColdPictureCrop(zoom: 0.2, centerX: 0.5, centerY: 0.5).clamped(width: 4000, height: 3000).zoom == 1)
        let invalido = ColdPictureCrop(zoom: .nan, centerX: .infinity, centerY: .nan).window(width: 4000, height: 3000)
        #expect(invalido.x.isFinite && invalido.y.isFinite && invalido.width > 0)
        let preso = ColdPictureCrop(zoom: 1, centerX: 0.99, centerY: 0.5).clamped(width: 4000, height: 3000)
        #expect(abs(preso.centerX - (1 - 3000 * 380 / 520 / 2 / 4000)) < 1e-9)
    }

    #if canImport(Darwin)
    /// Uma imagem de `largura` x `altura` com a metade da esquerda vermelha e a da direita azul.
    static func meiaMeia(largura: Int, altura: Int) throws -> CGImage {
        let contexto = try #require(ColdPictureSource.bitmap(width: largura, height: altura))
        contexto.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        contexto.fill(CGRect(x: 0, y: 0, width: largura / 2, height: altura))
        contexto.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        contexto.fill(CGRect(x: largura / 2, y: 0, width: largura - largura / 2, height: altura))
        return try #require(contexto.makeImage())
    }

    static func cor(_ p: ColdPicturePixels, _ x: Int, _ y: Int) -> (Int, Int, Int) {
        let i = (y * p.width + x) * 3
        return (Int(p.rgb[i]), Int(p.rgb[i + 1]), Int(p.rgb[i + 2]))
    }

    @Test("o desenho do recorte: centrado mostra as duas metades; puxado para a esquerda, so o vermelho")
    func desenhoDoRecorte() throws {
        let imagem = try Self.meiaMeia(largura: 1200, altura: 1040)
        let centro = try ColdPictureSource.render(imagem, crop: .centered)
        #expect(centro.width == 380 && centro.height == 520)
        #expect(Self.cor(centro, 20, 260).0 > 200 && Self.cor(centro, 20, 260).2 < 50)
        #expect(Self.cor(centro, 360, 260).2 > 200 && Self.cor(centro, 360, 260).0 < 50)
        // Encostada na esquerda: a janela e x 0 a 760 da foto, e a borda do vermelho (x 600) cai em 300 dos 380.
        let esquerda = try ColdPictureSource.render(imagem, crop: ColdPictureCrop(zoom: 1, centerX: 0, centerY: 0.5))
        #expect(Self.cor(esquerda, 10, 10).0 > 200 && Self.cor(esquerda, 290, 510).0 > 200)
        #expect(Self.cor(esquerda, 310, 260).2 > 200 && Self.cor(esquerda, 370, 260).2 > 200)
        // De cima para baixo: uma foto alta, vermelha em cima e azul embaixo; o recorte de cima e so vermelho, o de baixo so azul.
        let alta = try #require(ColdPictureSource.bitmap(width: 760, height: 2080))
        alta.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        alta.fill(CGRect(x: 0, y: 0, width: 760, height: 1040))
        alta.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        alta.fill(CGRect(x: 0, y: 1040, width: 760, height: 1040))
        let altaImagem = try #require(alta.makeImage())
        let topo = try ColdPictureSource.render(altaImagem, crop: ColdPictureCrop(zoom: 1, centerX: 0.5, centerY: 0))
        #expect(Self.cor(topo, 190, 5).0 > 200 && Self.cor(topo, 190, 515).0 > 200)
        let fundo = try ColdPictureSource.render(altaImagem, crop: ColdPictureCrop(zoom: 1, centerX: 0.5, centerY: 1))
        #expect(Self.cor(fundo, 190, 5).2 > 200 && Self.cor(fundo, 190, 515).2 > 200)
    }

    /// Um JPEG do ImageIO com a orientacao do EXIF, como o seletor entrega uma foto do iPhone.
    static func jpegComOrientacao(_ imagem: CGImage, _ orientacao: Int) throws -> Data {
        let dados = NSMutableData()
        let destino = try #require(CGImageDestinationCreateWithData(dados as CFMutableData, "public.jpeg" as CFString, 1, nil))
        let opcoes: [CFString: Any] = [kCGImagePropertyOrientation: orientacao, kCGImageDestinationLossyCompressionQuality: 0.9]
        CGImageDestinationAddImage(destino, imagem, opcoes as CFDictionary)
        #expect(CGImageDestinationFinalize(destino))
        return dados as Data
    }

    @Test("a foto do seletor: remontada antes do ImageIO, a orientacao do EXIF aplicada, e reduzida a 2048 px")
    func abrirAFoto() throws {
        let imagem = try Self.meiaMeia(largura: 400, altura: 200)
        // 6: girar 90 graus no sentido do relogio; a metade da esquerda (vermelha) vai para cima.
        let girada = try ColdPictureSource.open(try Self.jpegComOrientacao(imagem, 6))
        #expect(girada.width == 200 && girada.height == 400)
        let contexto = try #require(ColdPictureSource.bitmap(width: 200, height: 400))
        contexto.draw(girada, in: CGRect(x: 0, y: 0, width: 200, height: 400))
        let p = try ColdPictureSource.pixels(contexto, width: 200, height: 400)
        #expect(Self.cor(p, 100, 20).0 > 200 && Self.cor(p, 100, 380).2 > 200)
        // 8: no sentido contrario; o vermelho vai para baixo. 3: meia volta; o vermelho vai para a direita.
        let oito = try ColdPictureSource.open(try Self.jpegComOrientacao(imagem, 8))
        let c8 = try #require(ColdPictureSource.bitmap(width: 200, height: 400))
        c8.draw(oito, in: CGRect(x: 0, y: 0, width: 200, height: 400))
        let p8 = try ColdPictureSource.pixels(c8, width: 200, height: 400)
        #expect(Self.cor(p8, 100, 380).0 > 200 && Self.cor(p8, 100, 20).2 > 200)
        let tres = try ColdPictureSource.open(try Self.jpegComOrientacao(imagem, 3))
        #expect(tres.width == 400 && tres.height == 200)
        // Sem orientacao, como veio; e a grande sai reduzida.
        let grande = try Self.meiaMeia(largura: 4096, altura: 1024)
        let reduzida = try ColdPictureSource.open(try Self.jpegComOrientacao(grande, 1))
        #expect(reduzida.width == 2048 && reduzida.height == 512)
        // O que nao e PNG nem JPEG basico nao chega ao ImageIO.
        #expect(throws: ColdPictureError.unreadable) { try ColdPictureSource.open(Data("GIF89a".utf8) + Data(count: 64)) }
        let progressivo = try Self.jpegComOrientacao(imagem, 1)
        var bytes = [UInt8](progressivo)
        let sof = try #require(bytes.firstRange(of: [0xFF, 0xC0]))
        bytes[sof.lowerBound + 1] = 0xC2
        #expect(throws: ColdPictureError.unreadable) { try ColdPictureSource.open(Data(bytes)) }
    }
    #endif

    @Test("a orientacao do EXIF lida em Swift, nas duas ordens de byte, e o que for torto fica 1")
    func orientacaoDoExif() {
        func jpeg(_ tiff: [UInt8]) -> [UInt8] {
            let conteudo = Array("Exif".utf8) + [0, 0] + tiff
            return [0xFF, 0xD8, 0xFF, 0xE1, UInt8((conteudo.count + 2) >> 8), UInt8((conteudo.count + 2) & 0xFF)] + conteudo + [0xFF, 0xD9]
        }
        let intel: [UInt8] = [0x49, 0x49, 0x2A, 0x00, 0x08, 0, 0, 0, 0x01, 0x00, 0x12, 0x01, 0x03, 0x00, 0x01, 0, 0, 0, 0x06, 0x00, 0, 0, 0, 0, 0, 0, 0, 0]
        let motorola: [UInt8] = [0x4D, 0x4D, 0x00, 0x2A, 0, 0, 0, 0x08, 0x00, 0x01, 0x01, 0x12, 0x00, 0x03, 0, 0, 0, 0x01, 0x00, 0x08, 0, 0, 0, 0, 0, 0, 0, 0]
        #expect(ColdPictureSource.exifOrientation(jpeg(intel)) == 6)
        #expect(ColdPictureSource.exifOrientation(jpeg(motorola)) == 8)
        var torto = intel
        torto[4] = 0xF0  // IFD fora do bloco
        #expect(ColdPictureSource.exifOrientation(jpeg(torto)) == 1)
        var fora = intel
        fora[18] = 9  // orientacao que nao existe
        #expect(ColdPictureSource.exifOrientation(jpeg(fora)) == 1)
        #expect(ColdPictureSource.exifOrientation([0xFF, 0xD8, 0xFF, 0xE1, 0x00]) == 1)
        #expect(ColdPictureSource.exifOrientation([0x89, 0x50]) == 1)
    }

    // MARK: Mensagens

    @Test("EscaliburImagemEntregar (20005) no fio, e o estado (20006) de outra imagem recusado")
    func mensagens() throws {
        let id = [UInt8](repeating: 0xAA, count: 32)
        let parte = ColdPictureWire.deliver(pictureID: id, total: 49_152, offset: 8000, data: [1, 2, 3])
        #expect(parte.type == 20005)
        #expect(parte.payload == [0x0A, 0x20] + id + [0x10, 0x80, 0x80, 0x03, 0x18, 0xC0, 0x3E, 0x22, 0x03, 0x01, 0x02, 0x03])
        let pergunta = ColdPictureWire.deliver(pictureID: id, total: 100, offset: 0, data: [])
        #expect(pergunta.payload == [0x0A, 0x20] + id + [0x10, 0x64, 0x18, 0x00, 0x22, 0x00])
        #expect(ColdMessageType.escaliburImagemEstado.rawValue == 20006)
        #expect(ColdMessageType.sentToDevice[.escaliburImagemEntregar] == "EscaliburImagemEntregar")

        var w = ProtoWriter()
        w.bytes(1, id)
        w.uint(2, 5)
        w.uint(4, 11)
        let estado = try ColdPictureWire.State(ProtoReader(w.bytes), pictureID: id)
        #expect(estado == ColdPictureWire.State(situation: .invalid, reason: .pictureOutOfFormat))
        var outra = ProtoWriter()
        outra.bytes(1, [UInt8](repeating: 0xBB, count: 32))
        outra.uint(2, 1)
        #expect(throws: ColdError.self) { try ColdPictureWire.State(ProtoReader(outra.bytes), pictureID: id) }
        // O registro de toques: so o estado volta, pequeno.
        #expect(ColdTapAudit.expectedFromDevice(.sendPicture).contains("escaliburImagemEstado"))
        #expect(ColdTapAudit.maximumBytes("escaliburImagemEstado") == 128)
    }

    // MARK: Entrega em partes

    @Test("a foto inteira num toque: pergunta, as partes de 4000 B, e o progresso ate o fim")
    func entregaNumToque() async throws {
        let foto = try Self.fotoDoDegrade.get()
        let aparelho = AparelhoDaImagem()
        let progresso = Progresso()
        let entrega = try await ColdPictureSender.send(foto, over: aparelho) { await progresso.anota($0.received) }
        #expect(entrega == .complete)
        #expect(await aparelho.guardada == foto.jpeg)
        let trocas = await aparelho.trocas
        #expect(trocas.first?.bytes == 0)
        #expect(trocas.dropFirst().map(\.bytes).allSatisfy { $0 > 0 && $0 <= ColdPictureFormat.partSize })
        #expect(ColdPictureFormat.partSize <= ColdPictureFormat.maximumPartSize)
        #expect(trocas.count == 1 + foto.parts && foto.parts == (foto.jpeg.count + 3999) / 4000)
        #expect(await progresso.valores.last == foto.jpeg.count)
    }

    @Test("o toque cai no meio (antes e depois de o aparelho guardar a parte) e o seguinte continua do recebidos")
    func retomada() async throws {
        let foto = try Self.fotoDoRuido.get()
        #expect(foto.parts >= 3)
        for perdeAResposta in [false, true] {
            let aparelho = AparelhoDaImagem()
            // Cai na terceira troca do primeiro toque (a pergunta e duas partes).
            await aparelho.cai(depoisDe: 3, perdeAResposta: perdeAResposta)
            await #expect(throws: ColdNFCError.movedAway) { try await ColdPictureSender.send(foto, over: aparelho) }
            let guardado = await aparelho.recebidos
            #expect(guardado == (perdeAResposta ? 2 : 1) * ColdPictureFormat.partSize)
            // Toque seguinte: pergunta e segue dali, sem mandar de novo o que ja chegou.
            await aparelho.novoToque()
            #expect(try await ColdPictureSender.send(foto, over: aparelho) == .complete)
            let segundo = await aparelho.trocasDoToque
            #expect(segundo.first?.bytes == 0)
            #expect(segundo.dropFirst().first?.offset == guardado)
            #expect(await aparelho.guardada == foto.jpeg)
        }
    }

    @Test("parte repetida ou adiantada nao muda nada: o app segue o recebidos do aparelho")
    func aparelhoMandaNoDeslocamento() async throws {
        let foto = try Self.fotoDoRuido.get()
        let aparelho = AparelhoDaImagem()
        // O aparelho ja tem 16000 B desta foto (um toque anterior que caiu depois de guardar).
        await aparelho.jaTem(foto, ate: 16_000)
        #expect(try await ColdPictureSender.send(foto, over: aparelho) == .complete)
        #expect(await aparelho.trocas.dropFirst().first?.offset == 16_000)
        #expect(await aparelho.guardada == foto.jpeg)
    }

    @Test("cada resposta do aparelho vira o seu caso, e nada fica tentando para sempre")
    func cadaRespostaDoAparelho() async throws {
        let foto = try Self.fotoDoDegrade.get()
        func entrega(_ ajuste: (AparelhoDaImagem) async -> Void) async throws -> ColdPictureDelivery {
            let aparelho = AparelhoDaImagem()
            await ajuste(aparelho)
            return try await ColdPictureSender.send(foto, over: aparelho)
        }
        // Outro celular ou outra foto no meio, pedido em andamento, outra tela de encostar, a casca do despista.
        #expect(try await entrega { await $0.ocupado() } == .busy)
        #expect(try await entrega { await $0.outraFotoNoMeio() } == .busy)
        #expect(try await entrega { await $0.semCarteira() } == .invalid(.noWallet))
        // Ja inteira (o toque anterior entregou e caiu antes da resposta) e ja na previa.
        #expect(try await entrega { await $0.jaTem(foto, ate: foto.jpeg.count) } == .complete)
        #expect(try await entrega { await $0.emRevisao(foto) } == .inReview)
        // O aparelho recusa o formato ou o SHA-256.
        #expect(try await entrega { await $0.recusaOFormato() } == .invalid(.pictureOutOfFormat))
        let trocada = ColdPreparedPicture(jpeg: foto.jpeg, id: [UInt8](repeating: 7, count: 32), quality: foto.quality)
        let aparelho = AparelhoDaImagem()
        #expect(try await ColdPictureSender.send(trocada, over: aparelho) == .invalid(.wrongHash))
        // Maior que o teto: nem sai do app.
        let enorme = ColdPreparedPicture(jpeg: [UInt8](repeating: 0, count: 60_000), id: [UInt8](repeating: 1, count: 32), quality: 85)
        let vazio = AparelhoDaImagem()
        #expect(try await ColdPictureSender.send(enorme, over: vazio) == .tooLarge)
        #expect(await vazio.trocas.isEmpty)
        #expect(try await entrega { await $0.grandeDemais() } == .tooLarge)
        #expect(try await entrega { await $0.foraDeOrdem() } == .invalid(.outOfOrder))
        // Parado no mesmo recebidos, ou esquecendo a foto no meio: erro de protocolo, sem laco.
        await #expect(throws: ColdError.self) { try await entrega { await $0.parado() } }
        await #expect(throws: ColdError.self) { try await entrega { await $0.esqueceNoMeio() } }
        await #expect(throws: ColdError.self) { try await entrega { await $0.respondeAssinado() } }
        // Sem a licenca deste iPhone: o Failure do aparelho chega a quem chamou, e o app pede a licenca no aparelho.
        do {
            _ = try await entrega { await $0.semLicenca() }
            Issue.record("sem licenca devia falhar")
        } catch ColdError.device(let falha) {
            #expect(falha.isPermissionPending)
        }
        // Firmware de antes da foto: a mensagem e desconhecida.
        do {
            _ = try await entrega { await $0.firmwareAntigo() }
            Issue.record("firmware antigo devia falhar")
        } catch ColdError.device(let falha) {
            #expect(falha.isUnexpectedMessage)
        }
    }
}

actor Progresso {
    private(set) var valores: [Int] = []
    func anota(_ v: Int) { valores.append(v) }
}

/// O lado do aparelho da entrega da foto (`apps/common/imagem_entregar.py` do firmware, 28/11/2026), sem o NFC: o mesmo
/// estado (vazio, recebendo, completa, em revisao), as mesmas recusas e a conferencia da ultima parte (SHA-256 e o formato).
actor AparelhoDaImagem: ColdPictureLink {
    enum Estado { case vazio, recebendo, completa, emRevisao }
    struct Troca: Equatable {
        let offset: Int
        let bytes: Int
    }

    private var estado = Estado.vazio
    private var imagemID: [UInt8] = []
    private var total = 0
    private(set) var recebidos = 0
    private var buffer: [UInt8] = []
    private(set) var trocas: [Troca] = []
    private(set) var trocasDoToque: [Troca] = []
    private var ocupadoPorOutro = false
    private var carteira = true
    private var formatoRecusado = false
    private var paradoNoMeio = false
    private var esquece = false
    private var assinado = false
    private var licenca = true
    private var conhece = true
    private var queda: (depois: Int, perdeAResposta: Bool)?
    private var caiu = false

    var guardada: [UInt8]? { estado == .completa || estado == .emRevisao ? buffer : nil }

    func cai(depoisDe n: Int, perdeAResposta: Bool) { queda = (n, perdeAResposta) }
    func novoToque() { caiu = false; queda = nil; trocasDoToque = [] }
    func ocupado() { ocupadoPorOutro = true }
    func semCarteira() { carteira = false }
    func recusaOFormato() { formatoRecusado = true }
    func parado() { paradoNoMeio = true }
    func esqueceNoMeio() { esquece = true }
    func respondeAssinado() { assinado = true }
    func semLicenca() { licenca = false }
    func firmwareAntigo() { conhece = false }
    func grandeDemais() { total = -1 }
    func foraDeOrdem() { total = -2 }

    func outraFotoNoMeio() {
        estado = .recebendo
        imagemID = [UInt8](repeating: 0x33, count: 32)
        total = 30_000
        recebidos = 8000
    }

    func jaTem(_ foto: ColdPreparedPicture, ate n: Int) {
        estado = n >= foto.jpeg.count ? .completa : .recebendo
        imagemID = foto.id
        total = foto.jpeg.count
        recebidos = n
        buffer = Array(foto.jpeg[..<n])
    }

    func emRevisao(_ foto: ColdPreparedPicture) {
        jaTem(foto, ate: foto.jpeg.count)
        estado = .emRevisao
    }

    private func apagar() {
        estado = .vazio
        imagemID = []
        total = 0
        recebidos = 0
        buffer = []
    }

    func pictureState(id: [UInt8], total pedido: Int, offset: Int, data: [UInt8]) async throws -> ColdPictureWire.State {
        if caiu { throw ColdNFCError.movedAway }
        guard conhece else { throw ColdError.device(ColdFailure(code: 1, message: "Unexpected message")) }
        guard licenca else { throw ColdError.device(ColdFailure(code: 4, message: "Escalibur: allow this phone on the device first")) }
        let troca = Troca(offset: offset, bytes: data.count)
        if let queda, trocas.count + 1 >= queda.depois, !queda.perdeAResposta {
            // O campo caiu antes de a parte chegar: nada foi guardado.
            caiu = true
            throw ColdNFCError.movedAway
        }
        trocas.append(troca)
        trocasDoToque.append(troca)
        let resposta = responde(id: id, total: pedido, offset: offset, data: data)
        if let queda, trocas.count >= queda.depois, queda.perdeAResposta {
            // A parte chegou e foi guardada, mas a resposta se perdeu com o campo.
            caiu = true
            throw ColdNFCError.movedAway
        }
        return resposta
    }

    private func responde(id: [UInt8], total pedido: Int, offset: Int, data: [UInt8]) -> ColdPictureWire.State {
        if assinado { return .init(situation: .signed) }
        if total == -1 { return .init(situation: .tooLarge, reason: .doesNotFit) }
        if total == -2, !data.isEmpty { return .init(situation: .invalid, reason: .outOfOrder) }
        guard id.count == 32 else { return .init(situation: .invalid, reason: .malformed) }
        guard data.count <= ColdPictureFormat.maximumPartSize else { return .init(situation: .invalid, reason: .outOfOrder) }
        if ocupadoPorOutro { return .init(situation: .busy) }
        guard carteira else { return .init(situation: .invalid, reason: .noWallet) }
        switch estado {
        case .vazio:
            if data.isEmpty { return .init(situation: .empty) }
            if pedido > ColdPictureFormat.maximumBytes { return .init(situation: .tooLarge, reason: .doesNotFit) }
            guard pedido >= 4, offset == 0 else { return .init(situation: .invalid, reason: .outOfOrder) }
            estado = .recebendo
            imagemID = id
            total = pedido
            recebidos = 0
            buffer = []
        case _ where imagemID != id:
            return .init(situation: .busy)
        case .emRevisao:
            return .init(situation: .inReview, received: total)
        case .completa:
            return .init(situation: .complete, received: total)
        case .recebendo:
            if pedido != total {
                apagar()
                return .init(situation: .invalid, reason: .outOfOrder)
            }
        }
        if esqueceAgora(data) { return .init(situation: .empty) }
        if !data.isEmpty, offset == recebidos, !paradoNoMeio || recebidos == 0 {
            if recebidos + data.count > total {
                apagar()
                return .init(situation: .invalid, reason: .outOfOrder)
            }
            buffer += data
            recebidos += data.count
        }
        if recebidos < total { return .init(situation: .receiving, received: recebidos) }
        if Hash.sha256(buffer) != imagemID {
            apagar()
            return .init(situation: .invalid, reason: .wrongHash)
        }
        if formatoRecusado || !ColdJPEGCheck.accepts(buffer) {
            apagar()
            return .init(situation: .invalid, reason: .pictureOutOfFormat)
        }
        estado = .completa
        return .init(situation: .complete, received: total)
    }

    private func esqueceAgora(_ data: [UInt8]) -> Bool {
        guard esquece, !data.isEmpty, recebidos > 0 else { return false }
        apagar()
        return true
    }
}

/// Para qual tela do aparelho o app manda o dono com a foto (NFC-FORMATO 7.4, mudanca de 29/11/2026): o `build_version` dos
/// `Features` (campo 61) decide entre Receber do celular (2.13.1.3 em diante) e Conectar um celular.
@Suite("Carteira fria: tela da foto pela versao do firmware")
struct ColdPictureScreenTests {
    @Test("build_version 3 ou mais na base 2.13.1: Receber do celular; menor, ausente ou outra base: Conectar um celular")
    func telaPelaVersao() {
        #expect(ColdPictureScreen.forFirmware(base: "2.13.1", build: 3) == .receiveFromPhone)
        #expect(ColdPictureScreen.forFirmware(base: "2.13.1", build: 4) == .receiveFromPhone)
        #expect(ColdPictureScreen.forFirmware(base: "2.13.1", build: 2) == .connectPhone)
        #expect(ColdPictureScreen.forFirmware(base: "2.13.1", build: 0) == .connectPhone)
        #expect(ColdPictureScreen.forFirmware(base: "2.13.1", build: nil) == .connectPhone)
        #expect(ColdPictureScreen.forFirmware(base: nil, build: 3) == .connectPhone)
        #expect(ColdPictureScreen.forFirmware(base: nil, build: nil) == .connectPhone)
        #expect(ColdPictureScreen.forFirmware(base: "2.13.0", build: 5) == .connectPhone)
    }

    @Test("Features: o campo 61 (build_version) e lido; sem ele, nil; com ele, a busca das contas leva a tela certa")
    func campo61() throws {
        func features(_ build: UInt64?) -> [UInt8] {
            var w = ProtoWriter()
            w.string(1, "escaliburwallet.com"); w.uint(2, 2); w.uint(3, 13); w.uint(4, 1)
            w.uint(61, build)
            w.string(200, "0.1.0")
            return w.bytes
        }
        func tela(_ f: ColdFeatures) -> ColdPictureScreen {
            ColdPictureScreen.forFirmware(base: "\(f.version.major).\(f.version.minor).\(f.version.patch)", build: f.buildVersion)
        }
        let nova = try ColdFeatures(ProtoReader(features(3)))
        #expect(nova.buildVersion == 3 && nova.version == (2, 13, 1) && nova.escaliburVersion == "0.1.0")
        #expect(tela(nova) == .receiveFromPhone)
        let anterior = try ColdFeatures(ProtoReader(features(2)))
        #expect(anterior.buildVersion == 2 && tela(anterior) == .connectPhone)
        let semCampo = try ColdFeatures(ProtoReader(features(nil)))
        #expect(semCampo.buildVersion == nil && tela(semCampo) == .connectPhone)
        #expect(nova != anterior)
    }

    @Test("Recusa de Receber do celular: permitir em Conectar um celular; a recusa de Conectar um celular segue a de antes")
    func recusaDePermissao() {
        let receber = ColdFailure(code: 4, message: "Escalibur: allow this phone on Connect a phone first")
        #expect(receber.isAllowOnConnectScreen && receber.isPermissionPending)
        let conectar = ColdFailure(code: 4, message: "Escalibur: allow this phone on the device first")
        #expect(!conectar.isAllowOnConnectScreen && conectar.isPermissionPending)
        #expect(!ColdFailure(code: 3, message: "Escalibur: allow this phone on Connect a phone first").isAllowOnConnectScreen)
        #expect(!ColdFailure(code: 4, message: nil).isAllowOnConnectScreen)
    }
}
