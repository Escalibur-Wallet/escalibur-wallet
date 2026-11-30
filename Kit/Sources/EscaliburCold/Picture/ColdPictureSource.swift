/// O recorte da foto na moldura do aparelho (380 x 520, preencher), em conta pura: o app desenha a moldura com isto, e
/// `ColdPictureSource.render` corta a mesma janela.
public struct ColdPictureCrop: Sendable, Equatable {
    /// 1 preenche a moldura com a foto inteira na menor dimensao; ate 4 vezes mais perto.
    public var zoom: Double
    /// O centro da janela na foto, de 0 a 1 em cada eixo.
    public var centerX: Double
    public var centerY: Double

    public static let maximumZoom = 4.0
    public static let centered = ColdPictureCrop(zoom: 1, centerX: 0.5, centerY: 0.5)

    public init(zoom: Double, centerX: Double, centerY: Double) {
        self.zoom = zoom
        self.centerX = centerX
        self.centerY = centerY
    }

    /// A janela na foto, em pixels da foto, na proporcao 380:520 e sempre dentro dela.
    public func window(width: Double, height: Double) -> (x: Double, y: Double, width: Double, height: Double) {
        let aspect = Double(ColdPictureFormat.width) / Double(ColdPictureFormat.height)
        let z = min(max(zoom.isFinite ? zoom : 1, 1), Self.maximumZoom)
        var w: Double, h: Double
        if width / height > aspect {
            h = height
            w = height * aspect
        } else {
            w = width
            h = width / aspect
        }
        w /= z
        h /= z
        let cx = centerX.isFinite ? centerX : 0.5, cy = centerY.isFinite ? centerY : 0.5
        let x = min(max(cx * width - w / 2, 0), width - w)
        let y = min(max(cy * height - h / 2, 0), height - h)
        return (x, y, w, h)
    }

    /// O mesmo recorte com o zoom e o centro dentro dos limites (o que a moldura mostra de fato).
    public func clamped(width: Double, height: Double) -> ColdPictureCrop {
        let window = window(width: width, height: height)
        return ColdPictureCrop(zoom: min(max(zoom.isFinite ? zoom : 1, 1), Self.maximumZoom),
                               centerX: (window.x + window.width / 2) / width, centerY: (window.y + window.height / 2) / height)
    }
}

#if canImport(Darwin)
import CoreGraphics
import EscaliburCore
import Foundation
import ImageIO

/// Da foto escolhida aos pixels do aparelho, so na memoria: nada e gravado em arquivo.
///
/// A foto e de fora (qualquer coisa que chegou a galeria), e o ImageIO roda no processo que assina (docs/seguranca.md,
/// a logo de fora). Por isso o arquivo passa antes pelo `StrictImage` (PNG de 8 bits ou JPEG basico, so com o que desenha a
/// imagem: sem EXIF, XMP, perfil de cor, miniatura), com os tetos de uma foto de camera. O seletor do sistema entrega o HEIC ja
/// convertido em JPEG (`.compatible`), fora deste processo. A orientacao do EXIF, que a remontagem tira, e lida aqui em Swift
/// e aplicada no desenho. So entao o ImageIO decodifica, ja reduzido a 2048 px no lado maior.
public enum ColdPictureSource {
    /// Os tetos do arquivo do seletor: uma foto de 48 MP em JPEG cabe com folga.
    public static let maximumFileBytes = 40 * 1024 * 1024
    public static let maximumSide: UInt32 = 12_000
    /// O lado maior da foto aberta: com o zoom de 4 vezes, a janela ainda tem perto dos 520 px do aparelho.
    public static let workingSide = 2048

    /// A foto em pe, ate 2048 px, pronta para a moldura.
    public static func open(_ data: Data) throws -> CGImage {
        let bytes = [UInt8](data)
        let orientation = exifOrientation(bytes)
        guard let clean = StrictImage.sanitize(data, maxBytes: maximumFileBytes, maxSide: maximumSide, ignoresTrailingData: true),
              let source = CGImageSourceCreateWithData(clean as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) == 1,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: workingSide,
                  kCGImageSourceShouldCacheImmediately: true,
              ] as [CFString: Any] as CFDictionary)
        else { throw ColdPictureError.unreadable }
        return try upright(image, orientation: orientation)
    }

    /// Os 380 x 520 do recorte, em sRGB. O que for transparente fica preto.
    public static func render(_ image: CGImage, crop: ColdPictureCrop) throws -> ColdPicturePixels {
        let width = ColdPictureFormat.width, height = ColdPictureFormat.height
        let imageWidth = Double(image.width), imageHeight = Double(image.height)
        let window = crop.window(width: imageWidth, height: imageHeight)
        guard let context = bitmap(width: width, height: height) else { throw ColdPictureError.unreadable }
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        let scale = Double(width) / window.width
        // O CoreGraphics conta y de baixo para cima: o topo da janela vai para o topo do contexto.
        context.draw(image, in: CGRect(x: -window.x * scale, y: Double(height) - (imageHeight - window.y) * scale,
                                       width: imageWidth * scale, height: imageHeight * scale))
        return try pixels(context, width: width, height: height)
    }

    // MARK: Por dentro

    static func bitmap(width: Int, height: Int) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    }

    static func pixels(_ context: CGContext, width: Int, height: Int) throws -> ColdPicturePixels {
        guard let data = context.data else { throw ColdPictureError.unreadable }
        let stride = context.bytesPerRow
        let buffer = data.bindMemory(to: UInt8.self, capacity: stride * height)
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let s = y * stride + x * 4, d = (y * width + x) * 3
                rgb[d] = buffer[s]
                rgb[d + 1] = buffer[s + 1]
                rgb[d + 2] = buffer[s + 2]
            }
        }
        return ColdPicturePixels(width: width, height: height, rgb: rgb)
    }

    /// A foto em pe pela orientacao do EXIF (1 a 8, TIFF 6.0): 6 gira 90 graus no sentido do relogio, 8 no contrario, 3 meia
    /// volta, e 2, 4, 5 e 7 sao os espelhados.
    static func upright(_ image: CGImage, orientation: Int) throws -> CGImage {
        guard (2...8).contains(orientation) else { return image }
        let w = Double(image.width), h = Double(image.height)
        let turned = orientation >= 5
        let outWidth = turned ? h : w, outHeight = turned ? w : h
        guard let context = bitmap(width: Int(outWidth), height: Int(outHeight)) else { throw ColdPictureError.unreadable }
        var t = CGAffineTransform.identity
        switch orientation {
        case 3, 4: t = t.translatedBy(x: outWidth, y: outHeight).rotated(by: .pi)
        case 5, 8: t = t.translatedBy(x: outWidth, y: 0).rotated(by: .pi / 2)
        case 6, 7: t = t.translatedBy(x: 0, y: outHeight).rotated(by: -.pi / 2)
        default: break
        }
        switch orientation {
        case 2, 4: t = t.translatedBy(x: w, y: 0).scaledBy(x: -1, y: 1)
        case 5, 7: t = t.translatedBy(x: w, y: 0).scaledBy(x: -1, y: 1)
        default: break
        }
        context.concatenate(t)
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let result = context.makeImage() else { throw ColdPictureError.unreadable }
        return result
    }

    /// A orientacao (etiqueta 0x0112) do IFD0 do EXIF de um JPEG, lida em Swift com cada tamanho conferido; 1 sem ela.
    static func exifOrientation(_ b: [UInt8]) -> Int {
        guard b.count > 4, b[0] == 0xFF, b[1] == 0xD8 else { return 1 }
        var i = 2
        while i + 4 <= b.count, b[i] == 0xFF {
            let marker = b[i + 1]
            // Os dados da imagem comecam: nada de EXIF depois disso.
            if marker == 0xDA || marker == 0xD9 { return 1 }
            let length = Int(b[i + 2]) << 8 | Int(b[i + 3])
            guard length >= 2, i + 2 + length <= b.count else { return 1 }
            if marker == 0xE1, length >= 16, Array(b[(i + 4)..<(i + 10)]) == [0x45, 0x78, 0x69, 0x66, 0x00, 0x00] {
                return tiffOrientation(Array(b[(i + 10)..<(i + 2 + length)])) ?? 1
            }
            i += 2 + length
        }
        return 1
    }

    static func tiffOrientation(_ t: [UInt8]) -> Int? {
        guard t.count >= 8 else { return nil }
        let little: Bool
        switch (t[0], t[1]) {
        case (0x49, 0x49): little = true
        case (0x4D, 0x4D): little = false
        default: return nil
        }
        func u16(_ p: Int) -> Int? {
            guard p >= 0, p + 2 <= t.count else { return nil }
            return little ? Int(t[p]) | Int(t[p + 1]) << 8 : Int(t[p]) << 8 | Int(t[p + 1])
        }
        func u32(_ p: Int) -> Int? {
            guard let a = u16(p), let b = u16(p + 2) else { return nil }
            return little ? a | b << 16 : a << 16 | b
        }
        guard u16(2) == 42, let ifd = u32(4), let count = u16(ifd), count <= 512 else { return nil }
        for entry in 0..<count {
            let p = ifd + 2 + entry * 12
            guard let tag = u16(p) else { return nil }
            guard tag == 0x0112 else { continue }
            // SHORT, uma contagem: o valor nos 2 primeiros bytes do campo.
            guard u16(p + 2) == 3, u32(p + 4) == 1, let value = u16(p + 8), (1...8).contains(value) else { return nil }
            return value
        }
        return nil
    }
}
#endif
