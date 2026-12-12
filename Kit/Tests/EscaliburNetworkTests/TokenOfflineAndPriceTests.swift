import EscaliburChains
import Foundation
import Testing
import EscaliburCore
@testable import EscaliburNetwork

/// O reconhecimento sem rede pela lista embarcada (catalogo-moedas.json do app) e o preco que sempre termina: os tokens do
/// relato do dono de 28/11/2026 (Volt Inu, BNB Tiger Inu, BNB Frog Inu, numa carteira de observacao).
@Suite("Tokens: reconhecimento pela lista embarcada e preco com prazo")
struct TokenOfflineAndPriceTests {
    static func catalog() throws -> CoinList {
        // No aparelho, a copia do repositorio que o testar-nucleo.sh leva (`caminhoNoAparelho`), e nao o caminho do Mac.
        let root = URL(fileURLWithPath: caminhoNoAparelho(#filePath)).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("App/EscaliburWallet/Resources/catalogo-moedas.json"))
        return try CoinList(data: data)
    }

    static func token(_ chainID: String, _ contract: String, _ symbol: String = "X", decimals: Int = 9) -> Asset {
        Asset(chainID: chainID, kind: .token(contract: contract), symbol: symbol, name: symbol, decimals: decimals, coingeckoID: nil,
              isStablecoin: false, origin: .discovered)
    }

    @Test("Volt Inu, BNB Tiger Inu e BNB Frog Inu: o id sai do contrato, em qualquer caixa, sem perguntar nada na hora")
    func donoDe28() throws {
        let list = try Self.catalog()
        // A Volt Inu entrou na lista conferida do app em 08/12/2026 (TokenRegistry): tem o id dele, e a lista embarcada nao o
        // repete, como o BNB Frog Inu.
        for chain in ["bnb", "ethereum", "polygon"] {
            for written in ["0x7f792db54b0e580cdc755178443f0430cf799aca", "0x7F792DB54B0E580CDC755178443F0430CF799ACA"] {
                let volt = Self.token(chain, written, "VOLT")
                #expect(TokenRegistry.listed(chainID: chain, kind: volt.kind)?.coingeckoID == "volt-inu-2")
                #expect(list.coinID(for: volt) == nil)
            }
        }
        // O homonimo "BNB Tiger OG" (id bnbtiger, outro contrato) nunca empresta a logo dele.
        #expect(list.coinID(for: Self.token("bnb", "0xf8584516b7d2c156c763c874d6813e06b57e4cb5", "BNBTIGER")) == "bnb-tiger-inu")
        #expect(list.coinID(for: Self.token("bnb", "0xac68931b666e086e9de380cfdb0fb5704a35dc2d", "BNBTIGER")) == "bnbtiger")
        // O BNB Frog Inu e da lista conferida do app (TokenRegistry): tem o id dele, e a lista embarcada nao o repete.
        let frog = Self.token("bnb", "0x64da67a12a46f1ddf337393e2da12ed0a507ad3d", "BNBFROG")
        #expect(TokenRegistry.listed(chainID: "bnb", kind: frog.kind)?.coingeckoID == "bnb-frog-inu")
        #expect(list.coinID(for: frog) == nil)
        // O mesmo contrato em outra rede, ou um contrato que a lista nao tem: nada.
        #expect(list.coinID(for: Self.token("base", "0xf8584516b7d2c156c763c874d6813e06b57e4cb5")) == nil)
        #expect(list.coinID(for: Self.token("bnb", "0x" + String(repeating: "1", count: 40))) == nil)
        // O que o indice diz e o que `confirms` aceita.
        let tiger = Self.token("bnb", "0xf8584516b7d2c156c763c874d6813e06b57e4cb5")
        #expect(list.confirms(id: "bnb-tiger-inu", asset: tiger) && !list.confirms(id: "bnbtiger", asset: tiger))
    }

    @Test("Dois ids com o mesmo contrato: o de melhor posicao; sem posicao, o primeiro na ordem alfabetica")
    func empate() throws {
        let contract = "0x" + String(repeating: "ab", count: 20)
        let json = """
        [["zeta-coin","zeta","Zeta",null,{"bnb":"\(contract)"}],
         ["alfa-coin","alfa","Alfa",null,{"bnb":"\(contract)"}],
         ["meio-coin","meio","Meio",700,{"ethereum":"\(contract)"}],
         ["topo-coin","topo","Topo",40,{"ethereum":"\(contract)"}]]
        """
        let list = try CoinList(data: Data(json.utf8))
        #expect(list.coinID(for: Self.token("bnb", contract)) == "alfa-coin")
        #expect(list.coinID(for: Self.token("ethereum", contract)) == "topo-coin")
    }

    // MARK: Logo (decisao do dono, 28/11/2026)

    @Test("Logo: no catalogo com arquivo embarcado, no catalogo sem arquivo (baixa), alto risco, imitacao e fora do catalogo")
    func logo() throws {
        let list = try Self.catalog()
        let memory = ContractReadingMemory()
        let tiger = Self.token("bnb", "0xf8584516b7d2c156c763c874d6813e06b57e4cb5", "BNBTIGER")
        #expect(TokenLogoPolicy.source(for: tiger, catalog: list, memory: memory) { $0 == "bnb-tiger-inu" } == .bundled("bnb-tiger-inu"))
        let shina = Self.token("ethereum", "0x243cacb4d5ff6814ad668c3e225246efa886ad5a", "SHI", decimals: 18)
        #expect(TokenLogoPolicy.source(for: shina, catalog: list, memory: memory) { _ in false } == .download("shina-inu"))
        // Alto risco no leitor de contrato: as letras, mesmo com o contrato confirmado (o exemplo era a Volt Inu, que entrou na
        // lista conferida em 08/12/2026; agora o mesmo BNB Tiger Inu, noutra memoria).
        let risky = Self.token("bnb", "0xf8584516b7d2c156c763c874d6813e06b57e4cb5", "BNBTIGER")
        let riskMemory = ContractReadingMemory()
        #expect(TokenLogoPolicy.source(for: risky, catalog: list, memory: riskMemory) { _ in true } == .bundled("bnb-tiger-inu"))
        let high = ContractRisk(findings: [.selfDestruct], subject: .token(listed: false))
        #expect(high.verdict == .high)
        _ = riskMemory.record(risky.id, high)
        #expect(TokenLogoPolicy.source(for: risky, catalog: list, memory: riskMemory) { _ in true } == .letters)
        // O simbolo do token imita uma moeda protegida (USDT na BNB Chain), com um contrato que a lista conhece: letras.
        let imitation = Self.token("bnb", "0xf8584516b7d2c156c763c874d6813e06b57e4cb5", "USDT")
        #expect(TokenLogoPolicy.source(for: imitation, catalog: list, memory: memory) { _ in true } == .letters)
        // Marcado suspeito (isca, poeira): letras.
        #expect(TokenLogoPolicy.source(for: tiger, catalog: list, suspicious: true, memory: memory) { _ in true } == .letters)
        // Fora do catalogo: letras, sem alarme.
        let unknown = Self.token("bnb", "0x" + String(repeating: "2", count: 40), "NOVO")
        #expect(TokenLogoPolicy.source(for: unknown, catalog: list, memory: memory) { _ in true } == .letters)
        #expect(TokenLogoPolicy.source(for: tiger, catalog: nil, memory: memory) { _ in true } == .letters)
    }

    // MARK: Preco

    final class Fake: ReaderTransport, @unchecked Sendable {
        typealias Handler = @Sendable (URL) async throws -> Data
        private let lock = NSLock()
        private var routes: [String: Handler] = [:]
        func on(_ key: String, _ handler: @escaping Handler) { lock.withLock { routes[key] = handler } }
        func send(_ request: ReaderRequest) async throws -> Data {
            let key = (request.url.host ?? "") + request.url.path
            guard let handler = lock.withLock({ routes[key] }) else { throw HTTPClient.Failure.status(404) }
            return try await handler(request.url)
        }
    }

    static let price = "api.coingecko.com/api/v3/simple/price"

    @Test("A fonte sem o id: os outros chegam, e o que nao tem preco fica de fora sem erro")
    func fonteSemOID() async throws {
        let fake = Fake()
        fake.on(Self.price) { _ in Data(#"{"bnb-frog-inu":{"usd":6.434117524749696e-20,"usd_24h_change":-0.24}}"#.utf8) }
        let service = MarketService(transport: fake)
        let quotes = try await service.quotes(ids: ["bnb-frog-inu", "nao-existe-na-fonte"], currency: "usd")
        #expect(quotes.keys.sorted() == ["bnb-frog-inu"])
        #expect(quotes["bnb-frog-inu"]?.price == 6.434117524749696e-20)
    }

    @Test("Um id com resposta torta no lote nao derruba os outros")
    func loteComIDInvalido() async throws {
        let fake = Fake()
        fake.on(Self.price) { _ in Data(#"{"bitcoin":{"usd":91000.5},"ruim":"sem dados","outro":{"usd":"abc"},"zero":{"usd":0}}"#.utf8) }
        let service = MarketService(transport: fake)
        let quotes = try await service.quotes(ids: ["bitcoin", "ruim", "outro", "zero"], currency: "usd")
        #expect(quotes.keys.sorted() == ["bitcoin"])
    }

    @Test("A fonte que nunca responde: o pedido termina no prazo, e o preco por contrato tambem")
    func prazo() async throws {
        let fake = Fake()
        let hang: Fake.Handler = { _ in
            try await Task.sleep(for: .seconds(3600))
            return Data("{}".utf8)
        }
        fake.on(Self.price, hang)
        fake.on("api.coingecko.com/api/v3/simple/token_price/binance-smart-chain", hang)
        fake.on("api.coinpaprika.com/v1/contracts/bnb-binance-smart-chain", hang)
        let service = MarketService(transport: fake, deadline: 0.3)
        let started = ContinuousClock.now
        let quotes = try? await service.quotes(ids: ["bnb-frog-inu"], currency: "usd")
        #expect((quotes ?? [:]).isEmpty)
        let frog = Self.token("bnb", "0x64da67a12a46f1ddf337393e2da12ed0a507ad3d", "BNBFROG")
        let byContract = await service.tokenQuotes([frog], currency: "usd")
        #expect(byContract.isEmpty)
        // Sozinho termina em menos de 1 s; com a suite inteira e outros builds na maquina o relogio das tarefas atrasa (ja passou
        // de 90 s). O que vale e terminar muito antes da hora da fonte parada.
        #expect(ContinuousClock.now - started < .seconds(600))
    }
}

@Suite("Logo baixada uma vez e guardada pelo id da moeda (28/11/2026)", .serialized)
struct StoredCoinLogoTests {
    /// Um PNG 1x1 de verdade.
    static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01,
                           0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53, 0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
                           0x54, 0x78, 0x9C, 0x63, 0xF8, 0xCF, 0xC0, 0x00, 0x00, 0x03, 0x01, 0x01, 0x00, 0xC9, 0xFE, 0x92, 0xEF, 0x00, 0x00, 0x00,
                           0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82])

    @Test("Primeira vez grava a regravada; depois le do disco sem rede; sem cache, nada (as letras); apagar tudo limpa")
    func guardada() throws {
        let id = "teste-logo-\(UUID().uuidString.lowercased().prefix(8))"
        #expect(ImageLoader.storedLogo(id: id) == nil)
        ImageLoader.storeLogo(Self.png, id: id)
        #expect(ImageLoader.storedLogo(id: id) == Self.png)
        // O nome do arquivo sai so do id da moeda, resumido: nem o id em claro nem um endereco.
        let file = try #require(ImageLoader.logoFile(id: id))
        #expect(!file.lastPathComponent.contains(id) && file.lastPathComponent.hasPrefix("moeda-"))
        // O que nao passa no leitor rigido nao e guardado, nem lido de volta se aparecer na pasta.
        ImageLoader.storeLogo(Self.png + Data([0]), id: id + "-x")
        #expect(ImageLoader.storedLogo(id: id + "-x") == nil)
        try (Self.png + Data([0])).write(to: try #require(ImageLoader.logoFile(id: id + "-y")))
        #expect(ImageLoader.storedLogo(id: id + "-y") == nil)
        // Um id fora do formato do CoinGecko nao vira arquivo.
        #expect(ImageLoader.logoFile(id: "../fora") == nil)
        ImageLoader.eraseStored()
        #expect(ImageLoader.storedLogo(id: id) == nil)
    }

    /// Um PNG cinza de `width` x 1 de verdade (CRC de cada bloco, IDAT em zlib sem compressao).
    static func png(width: Int) -> Data {
        func crc(_ bytes: [UInt8]) -> UInt32 {
            var value: UInt32 = 0xFFFF_FFFF
            for byte in bytes {
                value ^= UInt32(byte)
                for _ in 0..<8 { value = value & 1 != 0 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
            }
            return value ^ 0xFFFF_FFFF
        }
        func be(_ value: UInt32) -> [UInt8] { [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)] }
        func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
            let typed = Array(type.utf8) + body
            return be(UInt32(body.count)) + typed + be(crc(typed))
        }
        let raw = [UInt8(0)] + [UInt8](repeating: 0x80, count: width)
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in raw { a = (a + UInt32(byte)) % 65_521; b = (b + a) % 65_521 }
        let length = UInt16(raw.count)
        let zlib: [UInt8] = [0x78, 0x01, 0x01, UInt8(length & 0xFF), UInt8(length >> 8), UInt8(~length & 0xFF), UInt8(~length >> 8)] + raw + be(b << 16 | a)
        let header = be(UInt32(width)) + be(1) + [8, 0, 0, 0, 0]
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + chunk("IHDR", header) + chunk("IDAT", zlib) + chunk("IEND", []))
    }

    @Test("A guardada de 25 px (a miniatura da busca, de antes de 29/11/2026) conta como faltando uma vez; a de 256 px fica")
    func pequenaBaixaDeNovo() throws {
        let id = "teste-pequena-\(UUID().uuidString.lowercased().prefix(8))"
        let small = Self.png(width: 25), large = Self.png(width: 256)
        #expect(ImageLoader.pngWidth(small) == 25 && ImageLoader.pngWidth(large) == 256 && ImageLoader.pngWidth(Data("x".utf8)) == nil)
        // A guardada antes da regra: pequena e sem a marca.
        let file = try #require(ImageLoader.logoFile(id: id))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try small.write(to: file)
        #expect(ImageLoader.storedLogo(id: id) != nil)
        #expect(ImageLoader.storedLogoNeedsUpgrade(id: id))
        // Baixada de novo e ainda pequena: fica, e nao e pedida outra vez (sem laco).
        ImageLoader.storeLogo(small, id: id)
        #expect(!ImageLoader.storedLogoNeedsUpgrade(id: id))
        // A grande no lugar: fica, e a marca sai.
        ImageLoader.storeLogo(large, id: id)
        #expect(ImageLoader.storedLogo(id: id) == large)
        #expect(!ImageLoader.storedLogoNeedsUpgrade(id: id))
        try small.write(to: file)
        #expect(ImageLoader.storedLogoNeedsUpgrade(id: id))
        // Sem logo guardada, nada a refazer.
        #expect(!ImageLoader.storedLogoNeedsUpgrade(id: id + "-nada"))
        ImageLoader.eraseStored()
    }

    @Test("A logo grande no lugar da miniatura e da pequena do CoinGecko; outro endereco fica igual")
    func grande() throws {
        let thumb = try #require(URL(string: "https://coin-images.coingecko.com/coins/images/28600/thumb/bonk.jpg?1696527587"))
        #expect(ImageLoader.largeVariant(thumb).absoluteString == "https://coin-images.coingecko.com/coins/images/28600/large/bonk.jpg?1696527587")
        let small = try #require(URL(string: "https://assets.coingecko.com/coins/images/1/small/bitcoin.png"))
        #expect(ImageLoader.largeVariant(small).absoluteString == "https://assets.coingecko.com/coins/images/1/large/bitcoin.png")
        let other = try #require(URL(string: "https://example.com/thumb/x.png"))
        #expect(ImageLoader.largeVariant(other) == other)
    }

    @Test("O teto da pasta: saem as mais antigas")
    func teto() throws {
        let pasta = FileManager.default.temporaryDirectory.appendingPathComponent("logos-teto-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: pasta, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: pasta) }
        for index in 0..<5 {
            let file = pasta.appendingPathComponent("moeda-\(index)")
            try Data(repeating: UInt8(index), count: 1000).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: TimeInterval(1_000_000 + index))], ofItemAtPath: file.path)
        }
        ImageLoader.trim(pasta, limit: 2500)
        let ficaram = try FileManager.default.contentsOfDirectory(atPath: pasta.path).sorted()
        #expect(ficaram == ["moeda-3", "moeda-4"])
    }
}
