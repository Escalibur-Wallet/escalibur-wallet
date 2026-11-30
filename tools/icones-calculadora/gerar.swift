// Gera os quatro icones do modo calculadora (1024 x 1024, sem transparencia) a partir da
// composicao do prototipo aprovado (icones.js, ESPECIFICACAO.md §2). Desenho nosso, chapado.
//
//   swift tools/icones-calculadora/gerar.swift <pasta Assets.xcassets>
//
// Grava <Nome>.appiconset/<nome>-1024.png, a versao em tons de cinza <nome>-1024-tinted.png e o Contents.json de cada um.
// Tambem refaz o Contents.json do AppIcon (o desenho dele, wallet-1024.png, nao muda) e o wallet-1024-tinted.png dele.
//
// As aparencias (29/11/2026): sem uma entrada "dark" no conjunto, o iOS 18 em diante gera sozinho a versao escura do
// icone, separando a espada do fundo e invertendo as duas cores (fundo preto, espada lima). O aviso "Voce mudou o icone"
// do sistema, no modo escuro, mostrava essa versao, e nao o icone da tela de inicio (visto no iPhone do dono). Cada
// conjunto declara entao a aparencia escura com o MESMO arquivo: o icone nunca muda de cara no modo escuro. A tingida
// ("tinted") e a mesma arte em tons de cinza, como a Apple pede: o iPhone pinta o claro com a cor escolhida e deixa o
// escuro escuro (a espada continua escura sobre o quadrado tingido; na calculadora, as teclas e os sinais seguem o desenho).
import AppKit
import CoreGraphics
import Foundation

struct Variant { let set: String; let file: String; let bg: UInt32; let border: UInt32; let key: UInt32; let accent: UInt32; let glyph: UInt32; let onAccent: UInt32 }

let variants = [
    Variant(set: "CalcLaranja", file: "calc-laranja", bg: 0x1E1E1E, border: 0x121212, key: 0x404040, accent: 0xFF7A00, glyph: 0xFFFFFF, onAccent: 0xFFFFFF),
    Variant(set: "CalcAzul", file: "calc-azul", bg: 0x1E1E1E, border: 0x121212, key: 0x404040, accent: 0x2F7BFF, glyph: 0xFFFFFF, onAccent: 0xFFFFFF),
    Variant(set: "CalcGrafite", file: "calc-grafite", bg: 0x1E1E1E, border: 0x121212, key: 0x404040, accent: 0xF2F2F2, glyph: 0xFFFFFF, onAccent: 0x1E1E1E),
    Variant(set: "CalcClaro", file: "calc-claro", bg: 0xF7F7F8, border: 0xE4E4E8, key: 0xE1E1E6, accent: 0x2F7BFF, glyph: 0x1E1E1E, onAccent: 0xFFFFFF),
]

let M: CGFloat = 60, K: CGFloat = 430, GAP: CGFloat = 44, N: CGFloat = 3.8
let STROKE: CGFloat = 36, ARM: CGFloat = 190, XBOX: CGFloat = 160, EQW: CGFloat = 190, EQT: CGFloat = 32, EQGAP: CGFloat = 46

func color(_ hex: UInt32) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
}

/// Superelipse com expoente N, 128 pontos, como no prototipo.
func squircle(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let cx = x + w / 2, cy = y + h / 2, a = w / 2, b = h / 2
    for i in 0..<128 {
        let t = CGFloat(i) / 128 * .pi * 2
        let c = cos(t), s = sin(t)
        let px = cx + a * (c < 0 ? -1 : 1) * pow(abs(c), 2 / N)
        let py = cy + b * (s < 0 ? -1 : 1) * pow(abs(s), 2 / N)
        if i == 0 { path.move(to: CGPoint(x: px, y: py)) } else { path.addLine(to: CGPoint(x: px, y: py)) }
    }
    path.closeSubpath()
    return path
}

func bar(_ ctx: CGContext, _ cx: CGFloat, _ cy: CGFloat, _ w: CGFloat, _ h: CGFloat) {
    ctx.fill(CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h))
}

func render(_ v: Variant) -> Data {
    let size = 1024
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    // O SVG tem o y para baixo.
    ctx.translateBy(x: 0, y: CGFloat(size))
    ctx.scaleBy(x: 1, y: -1)
    ctx.setShouldAntialias(true)
    ctx.setFillColor(color(v.bg))
    ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
    // A borda interna de 12, acompanhando o recorte do iPhone.
    ctx.setStrokeColor(color(v.border))
    ctx.setLineWidth(12)
    ctx.addPath(CGPath(roundedRect: CGRect(x: 6, y: 6, width: 1012, height: 1012), cornerWidth: 223, cornerHeight: 223, transform: nil))
    ctx.strokePath()
    let p0 = M, p1 = M + K + GAP
    func ctr(_ p: CGFloat) -> CGFloat { p + K / 2 }
    for (x, y, accent) in [(p0, p0, false), (p1, p0, false), (p0, p1, false), (p1, p1, true)] {
        ctx.setFillColor(color(accent ? v.accent : v.key))
        ctx.addPath(squircle(x, y, K, K))
        ctx.fillPath()
    }
    ctx.setFillColor(color(v.glyph))
    bar(ctx, ctr(p0), ctr(p0), ARM, STROKE)
    bar(ctx, ctr(p0), ctr(p0), STROKE, ARM)
    bar(ctx, ctr(p1), ctr(p0), ARM, STROKE)
    let xl = XBOX * sqrt(2) - STROKE
    ctx.saveGState()
    ctx.translateBy(x: ctr(p0), y: ctr(p1))
    ctx.rotate(by: .pi / 4)
    bar(ctx, 0, 0, xl, STROKE)
    bar(ctx, 0, 0, STROKE, xl)
    ctx.restoreGState()
    ctx.setFillColor(color(v.onAccent))
    let off = (EQGAP + EQT) / 2
    bar(ctx, ctr(p1), ctr(p1) - off, EQW, EQT)
    bar(ctx, ctr(p1), ctr(p1) + off, EQW, EQT)
    let image = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: image)
    return rep.representation(using: .png, properties: [:])!
}

/// A mesma arte em tons de cinza (Gray Gamma 2.2, sem transparencia), para a aparencia tingida.
func grayscale(_ png: Data) -> Data {
    let source = NSBitmapImageRep(data: png)!.cgImage!
    let space = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!
    let ctx = CGContext(data: nil, width: source.width, height: source.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    ctx.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    return rep.representation(using: .png, properties: [:])!
}

/// O Contents.json de um icone de tamanho unico com as tres aparencias: a padrao, a escura (o mesmo arquivo) e a tingida.
func contents(_ file: String) -> String {
    """
    { "images" : [ { "filename" : "\(file)-1024.png", "idiom" : "universal", "platform" : "ios", "size" : "1024x1024" }, \
    { "appearances" : [ { "appearance" : "luminosity", "value" : "dark" } ], "filename" : "\(file)-1024.png", "idiom" : "universal", "platform" : "ios", "size" : "1024x1024" }, \
    { "appearances" : [ { "appearance" : "luminosity", "value" : "tinted" } ], "filename" : "\(file)-1024-tinted.png", "idiom" : "universal", "platform" : "ios", "size" : "1024x1024" } ], \
    "info" : { "author" : "xcode", "version" : 1 } }

    """
}

let root = URL(fileURLWithPath: CommandLine.arguments[1])
for v in variants {
    let dir = root.appendingPathComponent("\(v.set).appiconset")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let png = render(v)
    try png.write(to: dir.appendingPathComponent("\(v.file)-1024.png"))
    try grayscale(png).write(to: dir.appendingPathComponent("\(v.file)-1024-tinted.png"))
    try contents(v.file).write(to: dir.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
    print("ok \(v.set)")
}

// O icone da Escalibur: o desenho fica como esta; so as aparencias.
let primary = root.appendingPathComponent("AppIcon.appiconset")
let wallet = try Data(contentsOf: primary.appendingPathComponent("wallet-1024.png"))
try grayscale(wallet).write(to: primary.appendingPathComponent("wallet-1024-tinted.png"))
try contents("wallet").write(to: primary.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
print("ok AppIcon")
