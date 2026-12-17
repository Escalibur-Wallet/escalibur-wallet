import EscaliburChains
import EscaliburCore
import EscaliburNetwork
import SwiftUI
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// O logo de uma moeda, embarcado no app, com o selo da rede quando o ativo nao
/// esta na rede nativa dele (USDC na Base leva selo; ETH na Ethereum nao).
struct CoinLogo: View {
    let coingeckoID: String?
    var symbol: String = ""
    var size: CGFloat = 40
    var network: Chain? = nil
    var networkCount: Int = 1
    var remoteURL: URL? = nil
    var ringColor: Color = Palette.void
    /// Token fora da lista (custom ou descoberto). Mostra a logo da moeda que a lista embarcada confirma pelo contrato
    /// (`TokenLogoPolicy`, decisao do dono de 28/11/2026); sem confirmacao, com alto risco, suspeito ou imitando outra
    /// moeda, so as letras em ASCII. A logo escolhida por quem cria o token nunca aparece.
    var unverified: Bool = false
    /// O ativo pelo contrato: o token fora da lista (a lista embarcada diz qual moeda ele e) ou o da lista sem arquivo.
    var logoAsset: Asset? = nil
    /// O token marcado suspeito (isca, poeira, imitacao): so as letras.
    var suspicious: Bool = false
    /// A moeda que a busca da troca confirmou pelas duas fontes no contrato de `logoAsset` E que um fato mais forte liga a ele
    /// (`TradeCatalog.OnChainFind.logoCoinID`: o CoinGecko de agora na propria moeda, ou a lista embarcada na moeda ou numa
    /// ponte oficial dela, `CoinList.bridges`; pentest de 15/12/2026, D1): vale so quando a lista embarcada nao reconhece o contrato, so a logo
    /// embarcada, e com todas as travas de `TokenLogoPolicy`.
    var tiedCoinID: String? = nil
    /// So a logo embarcada ou a ja guardada no aparelho; nunca uma consulta (auditoria de 17/12/2026, L2): as telas de "Todas
    /// as carteiras" mostram tokens de outras carteiras, as silenciosas inclusive, e a busca da logo pelo contrato (o CoinGecko
    /// e o download) sairia em rajada com os contratos delas. Sem a guardada, as letras.
    var storedOnly: Bool = false

    @State private var remote: UIImage?
    /// A lista embarcada, lida fora da linha principal: quando ela chega, a logo se redesenha.
    @State private var catalog: CoinList? = EmbeddedCatalog.loaded

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            base
                .frame(width: size, height: size)
            if let network, !isNative(on: network) {
                NetworkBadge(chain: network, size: size * 0.4, ring: ringColor)
                    .offset(x: size * 0.08, y: size * 0.08)
            } else if networkCount > 1 {
                Text("\(networkCount)")
                    .font(.system(size: size * 0.24, weight: .bold).monospacedDigit())
                    .foregroundStyle(Palette.ink)
                    .frame(width: size * 0.42, height: size * 0.42)
                    .background(Circle().fill(Palette.control))
                    .overlay(Circle().stroke(ringColor, lineWidth: 2))
                    .offset(x: size * 0.08, y: size * 0.08)
            }
        }
        .accessibilityHidden(true)
        .task(id: logoAsset?.id ?? remoteURL?.absoluteString) {
            if unverified || coingeckoID == nil, logoAsset != nil, catalog == nil { catalog = await EmbeddedCatalog.load() }
            // Sem a logo no pacote (desde 28/11/2026 so as grandes vao nele), a da moeda baixada uma vez e regravada, do disco:
            // aparece na hora e sem rede (decisao do dono). Token fora da lista, so a da moeda que a lista embarcada confirma.
            guard bundled == nil, let id = downloadID else { return }
            if let stored = ImageLoader.storedLogo(id: id), let image = SafeImage.decode(stored) {
                remote = image
                // A guardada de 25 px (a miniatura da busca, de antes de 29/11/2026): aparece agora, e a grande e baixada uma vez.
                guard ImageLoader.storedLogoNeedsUpgrade(id: id) else { return }
            }
            guard !storedOnly else { return }
            // A logo baixada conta como pedido da carteira aberta: logo depois de uma troca de ou para uma silenciosa, so depois
            // do intervalo (`WalletSwitchGap`), e no ar ate terminar (auditoria de 17/12/2026, L1).
            let pass = await WalletSwitchGap.shared.settle()
            guard pass.go else { return }
            defer { WalletSwitchGap.shared.ended(pass.wallet) }
            // Ainda nao baixada: do CoinGecko (ou do repositorio da Trust Wallet) pelo contrato da moeda conferida, nunca da que o
            // criador do token escolheu, e pelo `SafeImage` antes do ImageIO (auditoria 8, 14/11/2026).
            if unverified || coingeckoID == nil, let logoAsset {
                guard let url = await TokenLogoResolver.shared.logo(for: logoAsset),
                      let data = await ImageLoader.shared.data(for: url) else { return }
                if let image = await Self.shown(data, url: url, persist: false, id: id) { remote = image }
                return
            }
            if let logoAsset {
                guard let url = await TokenLogoResolver.shared.logo(for: logoAsset),
                      let data = await ImageLoader.shared.data(for: url) else { return }
                if let image = await Self.shown(data, url: url, persist: false, id: id) { remote = image }
                return
            }
            // Logo de moeda da lista ou do Mercado, a mesma para todo mundo: pode ficar guardada.
            // A grande do CoinGecko, nunca a miniatura (um endereco da busca guardado antes de 29/11/2026 ainda pode ser ela).
            guard !unverified, bundled == nil, let url = remoteURL.map(ImageLoader.largeVariant),
                  let data = await ImageLoader.shared.data(for: url, persist: true),
                  let image = await Self.shown(data, url: url, persist: true, id: id) else { return }
            remote = image
        }
    }

    /// A logo embarcada. Fora da lista, so a da moeda que a lista embarcada confirma pelo contrato de `logoAsset`
    /// (`TokenLogoPolicy`): o id lido na hora (busca, troca, reconhecimento) nao escolhe sozinho a logo de outra moeda.
    private var bundled: UIImage? {
        guard let id = shownID else { return nil }
        return UIImage(named: "logo-\(id)")
    }

    /// A regra da logo do token pelo contrato (`TokenLogoPolicy`): a embarcada, a baixada ou as letras.
    private var policySource: TokenLogoPolicy.Source {
        guard let logoAsset else { return .letters }
        return TokenLogoPolicy.source(for: logoAsset, catalog: catalog ?? EmbeddedCatalog.loaded, suspicious: suspicious,
                                      tiedCoinID: tiedCoinID) {
            UIImage(named: "logo-\($0)") != nil
        }
    }

    /// O id da logo: o da moeda da lista; no token fora dela (ou sem id), o que a lista embarcada confirma pelo contrato.
    private var shownID: String? {
        if !unverified, let id = coingeckoID { return Self.validID(id) ? id : nil }
        switch policySource {
        case .bundled(let id), .download(let id): return Self.validID(id) ? id : nil
        case .letters: return nil
        }
    }

    /// So um id no formato do CoinGecko (minusculas, numeros e hifen), como a regra do Android em `Logos.imagem`.
    private static func validID(_ id: String) -> Bool {
        (1...100).contains(id.count) && id.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    /// Sem logo da moeda, o token fora da lista fica nas letras.
    private var showsLetters: Bool { (unverified || coingeckoID == nil && logoAsset != nil) && bundled == nil && remote == nil }

    @ViewBuilder
    private var base: some View {
        // Fora da lista, so a logo que vem dentro do app (as maiores do CoinGecko, remontadas e revisadas no build por
        // tools/catalogo/baixar-logos.py), com o contrato confirmado pela lista embarcada: nada baixado nem aberto da internet.
        if showsLetters {
            let letters = TokenGlyph.letters(symbol)
            Circle().fill(Palette.control)
                .overlay {
                    if letters.isEmpty {
                        Image(systemName: "questionmark").font(.system(size: size * 0.36, weight: .semibold)).foregroundStyle(Palette.ink)
                    } else {
                        Text(letters).font(.system(size: size * 0.34, weight: .semibold)).foregroundStyle(Palette.ink)
                    }
                }
        } else if let image = bundled ?? remote {
            if Self.bareLogos.contains(shownID ?? "") {
                // Logo sem circulo proprio (o losango do ETH, as faixas do SOL): vai
                // num disco, com o glifo a 62%, para a coluna de circulos nao quebrar.
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .padding(size * 0.19)
                    .background(Circle().fill(Palette.control))
            } else {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .clipShape(Circle())
                    .background(Circle().fill(Self.darkLogos.contains(shownID ?? "") ? Palette.logoDisc : Color.clear))
            }
        } else {
            Circle().fill(Palette.control)
                .overlay(Text(String(symbol.prefix(2)).uppercased()).font(.system(size: size * 0.34, weight: .semibold)).foregroundStyle(Palette.inkSoft))
        }
    }

    /// A imagem que aparece: a decodificada pelo `SafeImage` (ja reduzida, so os pixels), e o PNG regravado dela passa a ser o
    /// unico guardado (`ImageLoader.rewrite`). Falha: nil, e a moeda fica com as letras.
    private static func shown(_ data: Data, url: URL, persist: Bool, id: String) async -> UIImage? {
        guard let image = SafeImage.decode(data) else { return nil }
        if let png = image.pngData() {
            await ImageLoader.shared.rewrite(png, for: url, persist: persist)
            // A regravada fica no disco pelo id da moeda: na proxima vez, sem rede.
            ImageLoader.storeLogo(png, id: id)
        }
        return image
    }

    /// O id da moeda cuja logo vem de fora: a da lista (ou do Mercado) sem arquivo no pacote, ou a que a lista embarcada
    /// confirma para o token fora dela (`TokenLogoPolicy`).
    private var downloadID: String? {
        if !unverified, let id = coingeckoID { return Self.validID(id) ? id : nil }
        guard case .download(let id) = policySource else { return nil }
        return Self.validID(id) ? id : nil
    }

    /// Logos escuros que somem no preto ganham um disco claro atras.
    static let darkLogos: Set<String> = ["ripple", "stellar"]
    static let bareLogos: Set<String> = ["ethereum", "solana", "tether", "weth"]

    private func isNative(on chain: Chain) -> Bool {
        coingeckoID == chain.coingeckoID
    }
}

struct NetworkBadge: View {
    static let bareNetworks: Set<String> = []
    let chain: Chain
    var size: CGFloat = 16
    var ring: Color = Palette.void

    var body: some View {
        Group {
            if chain.id == "base" {
                // A marca da Base (o quadrado) num disco azul cheio: o arquivo da
                // plataforma e um quadrado solto, que num circulo parece icone quebrado.
                Circle().fill(Color(hex: 0x0052FF))
                    .overlay(RoundedRectangle(cornerRadius: size * 0.06, style: .continuous).fill(Color.white).frame(width: size * 0.38, height: size * 0.38))
            } else if Self.bareNetworks.contains(chain.id), let image = UIImage(named: "rede-\(chain.id)") ?? UIImage(named: "logo-\(chain.coingeckoID)") {
                Image(uiImage: image).resizable().interpolation(.high).scaledToFit().padding(size * 0.18)
                    .background(Circle().fill(Palette.control))
            } else if let image = UIImage(named: "rede-\(chain.id)") ?? UIImage(named: "logo-\(chain.coingeckoID)") {
                Image(uiImage: image).resizable().interpolation(.high).scaledToFit().clipShape(Circle())
                    .background(Circle().fill(chain.id == "xrpl" || chain.id == "stellar" ? Palette.logoDisc : Palette.control))
            } else {
                Circle().fill(Palette.control)
            }
        }
        .frame(width: size, height: size)
        .overlay(Circle().stroke(ring, lineWidth: 2))
    }
}

/// Abre uma logo baixada da internet sem confiar nela: o decodificador de imagem roda
/// no mesmo processo que assina (auditoria 3, B4). Antes do ImageIO, o arquivo e remontado em Swift so com o que desenha
/// a imagem (`StrictImage`, auditoria 8): sem EXIF, XMP, perfil de cor nem bloco que o leitor nao conhece. Depois, so PNG
/// ou JPEG pelo tipo que o ImageIO le no arquivo, uma imagem so, ate 2048 px de lado, e reduzida para no maximo 256 px
/// antes de virar imagem na tela.
enum SafeImage {
    static let maxSide = 2048
    static let maxPixel = 256

    static func decode(_ received: Data) -> UIImage? {
        guard let data = StrictImage.sanitize(received) else { return nil }
        let noCache = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, noCache),
              CGImageSourceGetCount(source) == 1,
              let type = CGImageSourceGetType(source) as String?,
              type == UTType.png.identifier || type == UTType.jpeg.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, noCache) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= maxSide, height <= maxSide
        else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        return UIImage(cgImage: image)
    }
}
