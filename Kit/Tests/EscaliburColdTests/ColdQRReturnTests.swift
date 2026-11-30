#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import EscaliburCore
import Foundation
import Testing
@testable import EscaliburCold

private func hex(_ text: String) -> [UInt8] { Hex.decode(text.replacingOccurrences(of: " ", with: ""))! }

/// A volta da assinatura por QR cifrado (QR-VOLTA-PROJETO B e C), sem camera: os vetores das RFCs, o gerador do lado do
/// aparelho (`GeradorQuadrosQR`) e a montagem dos quadros em qualquer ordem, com repeticao, outro pedido, conflito e falta.
@Suite("Carteira fria: volta por QR cifrado")
struct ColdQRReturnTests {
    // MARK: Vetores das RFCs

    @Test("RFC 9285: os exemplos de codificacao e decodificacao do base45, e as entradas invalidas")
    func base45() {
        #expect(ColdBase45.encode(Array("AB".utf8)) == "BB8")
        #expect(ColdBase45.encode(Array("Hello!!".utf8)) == "%69 VD92EX0")
        #expect(ColdBase45.encode(Array("base-45".utf8)) == "UJCLQE7W581")
        #expect(ColdBase45.decode("QED8WEX0") == Array("ietf!".utf8))
        #expect(ColdBase45.decode("%69 VD92EX0") == Array("Hello!!".utf8))
        #expect(ColdBase45.decode("") == [])
        // "GGW" seria 65536: passa de dois bytes. Um caractere sobrando, minuscula e fora do alfabeto tambem nao.
        #expect(ColdBase45.decode("GGW") == nil)
        #expect(ColdBase45.decode("ZZZ") == nil)
        #expect(ColdBase45.decode("BB8A") == nil)
        #expect(ColdBase45.decode("bb8") == nil)
        #expect(ColdBase45.decode("BB#") == nil)
        // Um byte so: o par passa de 255.
        #expect(ColdBase45.decode("::") == nil)
        // Ida e volta em todos os valores de dois bytes nas pontas, e um byte solto.
        for valor in [0, 1, 255, 256, 0xEC00, 0xFFFE, 0xFFFF] {
            let bytes = [UInt8(valor >> 8), UInt8(valor & 0xFF)]
            #expect(ColdBase45.decode(ColdBase45.encode(bytes)) == bytes)
        }
        #expect(ColdBase45.decode(ColdBase45.encode([0xFF])) == [0xFF])
    }

    @Test("RFC 9285: o ultimo caractere nunca e espaco (trinca ate 32, par ate 5), entao cortar espaco do fim nao corta quadro")
    func base45SemEspacoNoFim() {
        for valor in 0...0xFFFF {
            let texto = ColdBase45.encode([UInt8(valor >> 8), UInt8(valor & 0xFF)])
            #expect(texto.last != " ")
        }
        for valor in 0...0xFF { #expect(ColdBase45.encode([UInt8(valor)]).last != " ") }
    }

    @Test("RFC 5869: casos 1 a 3 do HKDF-SHA256 do gerador")
    func hkdf() {
        let prk1 = GeradorQuadrosQR.extract(salt: hex("000102030405060708090a0b0c"), ikm: [UInt8](repeating: 0x0b, count: 22))
        #expect(Hex.encode(prk1) == "077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5")
        #expect(Hex.encode(GeradorQuadrosQR.expand(prk: prk1, info: hex("f0f1f2f3f4f5f6f7f8f9"), length: 42))
            == "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")
        let prk2 = GeradorQuadrosQR.extract(salt: Array(0x60...0xAF).map(UInt8.init), ikm: Array(0x00...0x4F).map(UInt8.init))
        #expect(Hex.encode(prk2) == "06a6b88c5853361a06104c9ceb35b45cef760014904671014a193f40c15fc244")
        #expect(Hex.encode(GeradorQuadrosQR.expand(prk: prk2, info: Array(0xB0...0xFF).map(UInt8.init), length: 82))
            == "b11e398dc80327a1c8e7f78c596a49344f012eda2d4efad8a050cc4c19afa97c59045a99cac7827271cb41c65e590e09"
            + "da3275600c2f09b8367793a9aca3db71cc30c58179ec3e87c14c01d5c1f3434f1d87")
        let prk3 = GeradorQuadrosQR.extract(salt: [], ikm: [UInt8](repeating: 0x0b, count: 22))
        #expect(Hex.encode(prk3) == "19ef24a32c717b167f33a91d6f648bdf96596776afdb6377ac434c1c293ccb04")
        #expect(Hex.encode(GeradorQuadrosQR.expand(prk: prk3, info: [], length: 42))
            == "8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8")
    }

    @Test("RFC 8439 2.8.2: o AEAD ChaCha20-Poly1305")
    func chachaPoly() throws {
        let pt = Array("Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.".utf8)
        let box = try ChaChaPoly.seal(pt, using: SymmetricKey(data: Array(0x80...0x9F).map(UInt8.init)),
                                      nonce: try ChaChaPoly.Nonce(data: hex("070000004041424344454647")), authenticating: hex("50515253c0c1c2c3c4c5c6c7"))
        #expect(Hex.encode(Array(box.ciphertext)) == "d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d63dbea45e8ca9671282fafb69da92728b"
            + "1a71de0a9e060b2905d6a5b67ecd3b3692ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc3ff4def08e4b7a9de576d26586cec64b6116")
        #expect(Hex.encode(Array(box.tag)) == "1ae10b594f09e26a7e902ecbd0600691")
    }

    /// RFC 9180 A.2.1: DHKEM(X25519, HKDF-SHA256), HKDF-SHA256, ChaCha20Poly1305, modo base, seq 0.
    enum A21 {
        static let info = hex("4f6465206f6e2061204772656369616e2055726e")
        static let skEm = hex("f4ec9b33b792c372c1d2c2063507b684ef925b8c75a42dbcbf57d63ccd381600")
        static let pkEm = hex("1afa08d3dec047a643885163f1180476fa7ddb54c6a8029ea33f95796bf2ac4a")
        static let skRm = hex("8057991eef8f1f1af18f4a9491d16a1ce333f695d4db8e38da75975c4478e0fb")
        static let pkRm = hex("4310ee97d88cc1f088a5576c77ab0cf5c3ac797f3d95139c6c84b5429c59662a")
        static let sharedSecret = "0bbe78490412b4bbea4812666f7916932b828bba79942424abb65244930d69a7"
        static let contexto = "00431df6cd95e11ff49d7013563baf7f11588c75a6611ee2a4404a49306ae4cfc5b69c5718a60cc5876c358d3f7fc31ddb598503f67be58ea1e798c0bb19eb9796"
        static let secret = "5b9cd775e64b437a2335cf499361b2e0d5e444d5cb41a8a53336d8fe402282c6"
        static let key = "ad2744de8e17f4ebba575b3f5f5a8fa1f69c2a07f6e7500bc60ca6e3e3ec1c91"
        static let baseNonce = "5c4d98150661b848853b547f"
        static let pt = hex("4265617574792069732074727574682c20747275746820626561757479")
        static let aad = hex("436f756e742d30")
        static let ct = "1c5250d8034ec2b784ba2cfd69dbdb8af406cfe3ff938e131f0def8c8b60b4db21993c62ce81883d2dd1b51a28"
    }

    @Test("RFC 9180 A.2.1: o gerador (lado do aparelho, montado a mao) da cada valor do vetor")
    func hpkeGerador() throws {
        #expect(try ColdCrypto.x25519PublicKey(scalar: A21.skRm) == A21.pkRm)
        let s = try GeradorQuadrosQR.selar(skE: A21.skEm, pkR: A21.pkRm, info: A21.info, aad: A21.aad, pt: A21.pt)
        #expect(s.enc == A21.pkEm)
        #expect(Hex.encode(s.sharedSecret) == A21.sharedSecret)
        #expect(Hex.encode(s.contexto) == A21.contexto)
        #expect(Hex.encode(s.secret) == A21.secret)
        #expect(Hex.encode(s.key) == A21.key)
        #expect(Hex.encode(s.baseNonce) == A21.baseNonce)
        #expect(Hex.encode(s.ct) == A21.ct)
    }

    @Test("RFC 9180 A.2.1: o lado do app (HPKE do CryptoKit, .Curve25519_SHA256_ChachaPoly) abre o vetor; tag ou aad trocados, nao")
    func hpkeApp() throws {
        let sk = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: A21.skRm)
        let blob = A21.pkEm + hex(A21.ct)
        #expect(ColdQRReturn.open(blob: blob, privateKey: sk, info: A21.info, aad: A21.aad) == A21.pt)
        var torto = blob
        torto[torto.count - 1] ^= 0x01
        #expect(ColdQRReturn.open(blob: torto, privateKey: sk, info: A21.info, aad: A21.aad) == nil)
        #expect(ColdQRReturn.open(blob: blob, privateKey: sk, info: A21.info, aad: hex("436f756e742d31")) == nil)
        #expect(ColdQRReturn.open(blob: blob, privateKey: sk, info: [], aad: A21.aad) == nil)
        // Chave efemera de ordem baixa (zero): nao abre.
        #expect(ColdQRReturn.open(blob: [UInt8](repeating: 0, count: 32) + hex(A21.ct), privateKey: sk, info: A21.info, aad: A21.aad) == nil)
    }

    // MARK: Montagem

    static let pedido = GeradorQuadrosQR.semente("pedido de teste")

    /// Um leitor com a chave de teste `nome` e os quadros que o aparelho mostraria para `escr`.
    static func cenario(_ nome: String = "a", pedido: [UInt8] = pedido, info: [UInt8]? = nil,
                        escr: [UInt8]? = nil) throws -> (leitor: ColdQRReturn, saida: GeradorQuadrosQR.Saida) {
        let skR = GeradorQuadrosQR.semente("skR " + nome)
        let leitor = ColdQRReturn(privateKey: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: skR), orderID: pedido)
        let mensagem = ColdOrderMessage(type: ColdMessageType.ethereumTxRequest.rawValue, payload: Array(repeating: 7, count: 70))
        let resposta = escr ?? ColdOrderWire.storedResult(.signed, orderID: pedido, messages: [mensagem])
        let saida = try GeradorQuadrosQR.gerar(pkR: leitor.publicKey, skE: GeradorQuadrosQR.semente("skE " + nome), pedidoID: info ?? pedido,
                                               escr: resposta)
        return (leitor, saida)
    }

    static func assinado(_ evento: ColdQRReturn.Event?) -> [ColdOrderMessage]? {
        if case .finished(.signed(let m)) = evento { return m }
        return nil
    }

    @Test("Cabecalho: 0xEC, tid de 8 bytes do SHA-256 da chave, i, N, L; chave nova a cada leitor")
    func cabecalho() throws {
        let (leitor, saida) = try Self.cenario()
        #expect(leitor.tid == Array(Hash.sha256(Array("Escalibur Cold QR tid v1".utf8) + leitor.publicKey).prefix(8)))
        #expect(saida.n == 3 && saida.versao == 5 && saida.blob.count == 72 + 74 + 48)
        for (i, quadro) in saida.quadros.enumerated() {
            let bytes = try #require(ColdBase45.decode(quadro))
            #expect(bytes[0] == 0xEC && Array(bytes[1..<9]) == leitor.tid && bytes[9] == UInt8(i) && bytes[10] == 3)
            #expect(Int(bytes[11]) << 8 | Int(bytes[12]) == saida.blob.count)
            #expect(quadro.utf8.allSatisfy { ColdBase45.alphabet.contains($0) })
        }
        #expect(saida.aad == [0xEC] + leitor.tid + [3, UInt8(saida.blob.count >> 8), UInt8(saida.blob.count & 0xFF)])
        let outro = ColdQRReturn(orderID: Self.pedido), mais = ColdQRReturn(orderID: Self.pedido)
        #expect(outro.publicKey != mais.publicKey && outro.tid != mais.tid && outro.publicKey.count == 32)
    }

    @Test("Montagem fora de ordem e com repeticao: X de N sobe so com indice novo, e o conjunto abre e confere")
    func foraDeOrdem() throws {
        var (leitor, saida) = try Self.cenario("ordem")
        #expect(leitor.progress.received == 0 && leitor.progress.total == nil)
        #expect(leitor.read(saida.quadros[2]) == .frame(isNew: true))
        #expect(leitor.progress.received == 1 && leitor.progress.total == 3)
        #expect(leitor.read(saida.quadros[2]) == .frame(isNew: false))
        #expect(leitor.read(saida.quadros[0]) == .frame(isNew: true))
        #expect(leitor.read(saida.quadros[0]) == .frame(isNew: false))
        #expect(leitor.progress.received == 2)
        let fim = leitor.read(saida.quadros[1])
        #expect(Self.assinado(fim)?.count == 1)
        // Depois do desfecho, nada mais muda.
        #expect(leitor.read(saida.quadros[1]) == .ignored)

        // Um Bitcoin grande (20 quadros, versao 7) e o teto (43 quadros, versao 10), embaralhados e repetidos.
        for (nome, _, escr) in GeradorQuadrosQR.respostas() where nome == "bitcoin_grande" || nome == "teto" {
            var (l, s) = try Self.cenario(nome, pedido: GeradorQuadrosQR.semente("Escalibur Cold QR vetor pedido"), escr: escr)
            #expect(s.n == (nome == "teto" ? 43 : 20) && s.versao == (nome == "teto" ? 10 : 7))
            var ordem = Array(s.quadros.indices.reversed())
            ordem.swapAt(0, ordem.count / 2)
            var ultimo: ColdQRReturn.Event = .ignored
            for i in ordem + ordem.prefix(5) {
                ultimo = l.read(s.quadros[i])
                if case .finished = ultimo { break }
                _ = l.read(s.quadros[i])
            }
            #expect(Self.assinado(ultimo) != nil, "\(nome): \(ultimo)")
        }
    }

    @Test("Faltando um quadro: nada abre, e o progresso para em N-1 de N")
    func faltandoUm() throws {
        var (leitor, saida) = try Self.cenario("falta", escr: ColdOrderWire.storedResult(.signed, orderID: Self.pedido,
                                                                                         messages: [ColdOrderMessage(type: 21, payload: Array(repeating: 1, count: 400))]))
        #expect(saida.n > 3)
        for (i, quadro) in saida.quadros.enumerated() where i != 1 { _ = leitor.read(quadro) }
        #expect(leitor.progress.received == saida.n - 1 && leitor.progress.total == saida.n)
    }

    @Test("Codigo de outro pedido (outro tid) e QR qualquer: ignorados, sem mexer no progresso")
    func outroPedido() throws {
        var (leitor, _) = try Self.cenario("meu")
        let (_, alheio) = try Self.cenario("outro")
        for quadro in alheio.quadros { #expect(leitor.read(quadro) == .otherOrder) }
        #expect(leitor.read("bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4") == .ignored)
        #expect(leitor.read("HTTPS://ESCALIBUR.APP") == .ignored)
        #expect(leitor.read("") == .ignored)
        #expect(leitor.progress.received == 0 && leitor.progress.total == nil)
    }

    @Test("Cabecalho fora das faixas (N, i, L, pedaco de tamanho errado): ignorado")
    func cabecalhoInvalido() throws {
        let (leitor, saida) = try Self.cenario("faixas")
        let bom = ColdBase45.decode(saida.quadros[0])!
        func com(_ mudar: (inout [UInt8]) -> Void) -> String {
            var b = bom
            mudar(&b)
            return ColdBase45.encode(b)
        }
        var l = leitor
        #expect(l.read(com { $0[0] = 0xED }) == .ignored)
        #expect(l.read(com { $0[10] = 2 }) == .ignored)
        #expect(l.read(com { $0[10] = 46 }) == .ignored)
        // N tem de ser o da C.3 para o L (194 B: 3 quadros).
        #expect(l.read(com { $0[10] = 4 }) == .ignored)
        // O texto tem o comprimento exato: espaco a mais no fim ou no comeco, ou um caractere a menos, e ignorado.
        #expect(l.read(saida.quadros[0] + " ") == .ignored)
        #expect(l.read(" " + saida.quadros[0]) == .ignored)
        #expect(l.read(String(saida.quadros[0].dropLast())) == .ignored)
        #expect(l.read(com { $0[9] = 3 }) == .ignored)
        #expect(l.read(com { $0[11] = 0; $0[12] = 119 }) == .ignored)
        #expect(l.read(com { $0[11] = 0x20; $0[12] = 0x31 }) == .ignored)
        #expect(l.read(com { $0.removeLast() }) == .ignored)
        #expect(l.read(com { $0.append(0) }) == .ignored)
        #expect(l.progress.received == 0)
    }

    /// Um quadro forjado com o tid certo e outro L (o N e o da C.3 para esse L), indice `i`, pedaco de lixo.
    static func forjado(_ tid: [UInt8], length: Int, index: Int) -> String {
        let n = ColdQRReturn.frameCount(length: length)!
        let range = ColdQRReturn.chunkRange(index: index, count: n, length: length)!
        return ColdBase45.encode(GeradorQuadrosQR.cabecalho(tid: tid, indice: index, n: n, length: length)
            + [UInt8](repeating: UInt8(truncatingIfNeeded: index &+ 9), count: range.count))
    }

    @Test("Quadro forjado com outro (N, L) chegando primeiro: vira outro conjunto, e o da Cold abre do lado dele")
    func formaConflitante() throws {
        var (leitor, saida) = try Self.cenario("forma")
        #expect(leitor.read(Self.forjado(leitor.tid, length: 300, index: 1)) == .frame(isNew: true))
        #expect(leitor.progress.received == 1 && leitor.progress.total == 5)
        #expect(leitor.read(saida.quadros[0]) == .frame(isNew: true))
        #expect(leitor.read(saida.quadros[1]) == .frame(isNew: true))
        // O "X de N" e o do conjunto mais adiantado.
        #expect(leitor.progress.received == 2 && leitor.progress.total == 3)
        #expect(Self.assinado(leitor.read(saida.quadros[2])) != nil)
    }

    @Test("Conjunto forjado completo: so ele sai (primeira falha, conflito, em silencio), e o da Cold continua e abre")
    func conjuntoForjadoCompleto() throws {
        var (leitor, saida) = try Self.cenario("forjado")
        _ = leitor.read(saida.quadros[0])
        for i in 0..<4 { #expect(leitor.read(Self.forjado(leitor.tid, length: 300, index: i)) == .frame(isNew: true)) }
        #expect(leitor.read(Self.forjado(leitor.tid, length: 300, index: 4)) == .retrying(.conflict))
        #expect(leitor.progress.received == 1 && leitor.progress.total == 3)
        _ = leitor.read(saida.quadros[1])
        #expect(Self.assinado(leitor.read(saida.quadros[2])) != nil)

        // Dois conjuntos forjados completos: a segunda falha para, com o motivo conflito.
        var (l2, _) = try Self.cenario("forjado2")
        for i in 0..<5 { _ = l2.read(Self.forjado(l2.tid, length: 300, index: i)) }
        var ultimo: ColdQRReturn.Event = .ignored
        for i in 0..<5 { ultimo = l2.read(Self.forjado(l2.tid, length: 310, index: i)) }
        #expect(ultimo == .didNotOpen(.conflict))
    }

    @Test("No maximo 4 conjuntos por tid: o quinto (N, L) tira o que esta ha mais tempo sem quadro novo")
    func quatroConjuntos() throws {
        var (leitor, saida) = try Self.cenario("conjuntos")
        _ = leitor.read(saida.quadros[0])
        for length in [300, 310, 320] { _ = leitor.read(Self.forjado(leitor.tid, length: length, index: 0)) }
        _ = leitor.read(saida.quadros[1])
        // O quinto: sai o de 300 (o mais parado), nao o da Cold, que acabou de ganhar um quadro.
        #expect(leitor.read(Self.forjado(leitor.tid, length: 330, index: 0)) == .frame(isNew: true))
        #expect(leitor.read(Self.forjado(leitor.tid, length: 300, index: 1)) == .frame(isNew: true))
        #expect(leitor.progress.received == 2 && leitor.progress.total == 3)
        #expect(Self.assinado(leitor.read(saida.quadros[2])) != nil)
    }

    @Test("Tag errado: a primeira falha descarta e recoleta em silencio; a segunda para com o motivo aead; nada vira ok")
    func tagErrado() throws {
        var (leitor, saida) = try Self.cenario("tag")
        var torto = ColdBase45.decode(saida.quadros[2])!
        torto[torto.count - 1] ^= 0x01
        let quadroTorto = ColdBase45.encode(torto)
        _ = leitor.read(saida.quadros[0]); _ = leitor.read(saida.quadros[1])
        #expect(leitor.read(quadroTorto) == .retrying(.aead))
        #expect(leitor.progress.received == 0 && leitor.progress.total == nil)
        _ = leitor.read(saida.quadros[0]); _ = leitor.read(saida.quadros[1])
        #expect(leitor.read(quadroTorto) == .didNotOpen(.aead))
        // Parado: nem o quadro certo abre mais. "Tentar de novo" recomeca com a mesma chave.
        #expect(leitor.read(saida.quadros[2]) == .ignored)
        leitor.restart()
        for quadro in saida.quadros.prefix(2) { _ = leitor.read(quadro) }
        #expect(Self.assinado(leitor.read(saida.quadros[2])) != nil)

        // Primeira falha e depois o conjunto certo: abre no ciclo seguinte.
        var (outro, s2) = try Self.cenario("tag2")
        var errado = ColdBase45.decode(s2.quadros[0])!
        errado[20] ^= 0x40
        _ = outro.read(ColdBase45.encode(errado)); _ = outro.read(s2.quadros[1])
        #expect(outro.read(s2.quadros[2]) == .retrying(.aead))
        for quadro in s2.quadros.prefix(2) { _ = outro.read(quadro) }
        #expect(Self.assinado(outro.read(s2.quadros[2])) != nil)
    }

    @Test("Mesmo indice com bytes diferentes: fica o mais novo; com um conjunto so, o motivo e aead")
    func conflitoDeIndice() throws {
        var (leitor, saida) = try Self.cenario("conflito")
        var outro = ColdBase45.decode(saida.quadros[1])!
        outro[15] ^= 0x01
        let diferente = ColdBase45.encode(outro)
        _ = leitor.read(saida.quadros[1])
        #expect(leitor.read(diferente) == .frame(isNew: false))
        _ = leitor.read(saida.quadros[0])
        #expect(leitor.read(saida.quadros[2]) == .retrying(.aead))
        _ = leitor.read(diferente); _ = leitor.read(saida.quadros[0])
        #expect(leitor.read(saida.quadros[2]) == .didNotOpen(.aead))
        // O mais novo vale: o certo por cima do diferente abre.
        var (l2, s2) = try Self.cenario("conflito2")
        var o2 = ColdBase45.decode(s2.quadros[1])!
        o2[15] ^= 0x01
        _ = l2.read(ColdBase45.encode(o2))
        #expect(l2.read(s2.quadros[1]) == .frame(isNew: false))
        _ = l2.read(s2.quadros[0])
        #expect(Self.assinado(l2.read(s2.quadros[2])) != nil)
    }

    @Test("Recusa e erro do aparelho voltam pelo mesmo caminho: declined e failed com o texto do Failure")
    func recusa() throws {
        func falha(_ codigo: UInt64, _ texto: String) -> ColdOrderMessage {
            var w = ProtoWriter()
            w.uint(1, codigo)
            w.string(2, texto)
            return ColdOrderMessage(type: ColdMessageType.failure.rawValue, payload: w.bytes)
        }
        var (l1, s1) = try Self.cenario("recusa", escr: ColdOrderWire.storedResult(.declined, orderID: Self.pedido, messages: [falha(4, "Cancelled")]))
        var fim1: ColdQRReturn.Event = .ignored
        for q in s1.quadros { fim1 = l1.read(q) }
        #expect(fim1 == .finished(.declined))
        var (l2, s2) = try Self.cenario("erro", escr: ColdOrderWire.storedResult(.error, orderID: Self.pedido, messages: [falha(99, "Firmware error")]))
        var fim2: ColdQRReturn.Event = .ignored
        for q in s2.quadros { fim2 = l2.read(q) }
        #expect(fim2 == .finished(.failed("Firmware error")))
    }

    @Test("Resposta de outro pedido: info de outro pedido nao abre; aberta com ESCR de outro pedido_id e invalida")
    func outroPedidoID() throws {
        let alheio = GeradorQuadrosQR.semente("outro pedido")
        var (l1, s1) = try Self.cenario("info", info: alheio)
        _ = l1.read(s1.quadros[0]); _ = l1.read(s1.quadros[1])
        #expect(l1.read(s1.quadros[2]) == .retrying(.aead))
        let escr = ColdOrderWire.storedResult(.signed, orderID: alheio, messages: [ColdOrderMessage(type: 59, payload: Array(repeating: 3, count: 70))])
        var (l2, s2) = try Self.cenario("escr", escr: escr)
        var fim: ColdQRReturn.Event = .ignored
        for q in s2.quadros { fim = l2.read(q) }
        guard case .invalid = fim else { Issue.record("esperava invalid: \(fim)"); return }
    }

    @Test("Espaco no comeco: o app nunca usa um par cujo tid faria todo quadro comecar com espaco; quadro cortado e ignorado")
    func espacoNoComeco() throws {
        for _ in 0..<3000 {
            let leitor = ColdQRReturn(orderID: Self.pedido)
            #expect(!ColdQRReturn.tidFirstBytesToAvoid.contains(leitor.tid[0]))
        }
        // Os seis valores sao os que dao espaco: 0xEC00 + b = 36 (mod 45).
        #expect(Set((0...255).filter { (0xEC00 + $0) % 45 == 36 }.map(UInt8.init)) == ColdQRReturn.tidFirstBytesToAvoid)
        // Um par de teste com tid[0] = 0x0A: o quadro comeca com espaco, e sem ele nao e lido.
        var nome = ""
        for k in 0..<5000 {
            let sk = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: GeradorQuadrosQR.semente("skR espaco \(k)"))
            if ColdQRReturn.tid(publicKey: Array(sk.publicKey.rawRepresentation))[0] == 0x0A { nome = "espaco \(k)"; break }
        }
        try #require(!nome.isEmpty)
        var (leitor, saida) = try Self.cenario(nome)
        #expect(saida.quadros.allSatisfy { $0.hasPrefix(" ") })
        for q in saida.quadros { #expect(leitor.read(String(q.dropFirst())) == .ignored) }
        var fim: ColdQRReturn.Event = .ignored
        for q in saida.quadros { fim = leitor.read(q) }
        #expect(Self.assinado(fim) != nil)
    }

    @Test("Toque 1: a chave_volta (campo 5, 32 B) so na primeira parte; nas outras e na pergunta de estado, ausente")
    func chaveVoltaNoPedido() {
        let id = [UInt8](repeating: 0x11, count: 32)
        let chave = [UInt8](repeating: 0x5A, count: 32)
        let primeira = ColdOrderWire.deliver(orderID: id, total: 721, offset: 0, data: [1, 2, 3], returnKey: chave)
        #expect(Hex.encode(primeira.payload) == "0a20" + String(repeating: "11", count: 32) + "10d10518002203010203" + "2a20" + String(repeating: "5a", count: 32))
        let estado = ColdOrderWire.deliver(orderID: id, total: 721, offset: 0, data: [], returnKey: chave)
        #expect(!Hex.encode(estado.payload).contains("2a20"))
        let segunda = ColdOrderWire.deliver(orderID: id, total: 9000, offset: 8000, data: [4], returnKey: chave)
        #expect(Hex.encode(segunda.payload) == "0a20" + String(repeating: "11", count: 32) + "10a84618c03e220104")
    }

    // MARK: Vetores para o firmware (tools/cold/vetores-qr)

    @Test("Vetores do app: tools/cold/vetores-qr/app.json e o que o gerador da hoje (ESCALIBUR_COLD_QR_GRAVAR=1 regrava)")
    func vetoresDoApp() throws {
        let arquivo = try GeradorQuadrosQR.arquivoDoApp()
        let caminho = GeradorQuadrosQR.pasta.appendingPathComponent("app.json")
        if ProcessInfo.processInfo.environment["ESCALIBUR_COLD_QR_GRAVAR"] == "1" {
            try FileManager.default.createDirectory(at: GeradorQuadrosQR.pasta, withIntermediateDirectories: true)
            try GeradorQuadrosQR.json(arquivo).write(to: caminho)
        }
        let gravado = try JSONDecoder().decode(GeradorQuadrosQR.Arquivo.self, from: Data(contentsOf: caminho))
        #expect(gravado == arquivo)
        // Cada caso abre pelo leitor do app, e as faixas do C.3 batem.
        for caso in arquivo.casos { try Self.conferir(caso, refazer: true) }
        #expect(arquivo.casos.map { "\($0.versao)/\($0.N ?? 0)" } == ["5/3", "5/3", "7/20", "10/43"])
    }

    static var vetorDoFirmware: URL? {
        if let caminho = ProcessInfo.processInfo.environment["ESCALIBUR_COLD_QR_VETOR"] { return URL(fileURLWithPath: caminho) }
        // A copia dentro do repositorio, e senao a que o agente do firmware grava no build dele.
        let caminhos = [GeradorQuadrosQR.pasta.appendingPathComponent("firmware.json"),
                        URL(fileURLWithPath: NSHomeDirectory() + "/projects/escalibur-cold/builds/palavras6/vetores-qr/firmware.json")]
        return caminhos.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    @Test("Vetor cruzado do firmware: os quadros do aparelho abrem no app, e com o mesmo skE o gerador da os mesmos bytes",
          .enabled(if: vetorDoFirmware != nil, "sem firmware.json (tools/cold/vetores-qr, builds/palavras6/vetores-qr do firmware, ou ESCALIBUR_COLD_QR_VETOR): o firmware ainda nao gerou"))
    func vetoresDoFirmware() throws {
        let url = try #require(Self.vetorDoFirmware)
        let arquivo = try JSONDecoder().decode(GeradorQuadrosQR.Arquivo.self, from: Data(contentsOf: url))
        #expect(!arquivo.casos.isEmpty)
        for caso in arquivo.casos { try Self.conferir(caso, refazer: caso.skE != nil) }
    }

    /// Um caso de vetor: os campos derivados batem, os quadros montam e abrem pelo `ColdQRReturn` com o `skR`, o texto claro e o
    /// `escr`; com `refazer`, o gerador com o mesmo `skE` da o mesmo bloco e os mesmos quadros, byte a byte.
    static func conferir(_ caso: GeradorQuadrosQR.Caso, refazer: Bool) throws {
        let skR = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hex(caso.skR))
        #expect(Hex.encode(Array(skR.publicKey.rawRepresentation)) == caso.pkR, "\(caso.nome): pkR")
        let pedido = hex(caso.pedido_id)
        // Os campos derivados, quando o vetor os traz (o do firmware so traz chaves, pedido, ESCR, faixa e quadros).
        if let tid = caso.tid { #expect(tid == Hex.encode(ColdQRReturn.tid(publicKey: hex(caso.pkR))), "\(caso.nome): tid") }
        if let info = caso.info { #expect(info == Hex.encode(ColdQRReturn.info(orderID: pedido)), "\(caso.nome): info") }
        if let L = caso.L, let blob = caso.blob { #expect(L == hex(caso.escr).count + 48 && L == hex(blob).count, "\(caso.nome): L") }
        if let N = caso.N { #expect(caso.quadros.count == N, "\(caso.nome): N") }
        var leitor = ColdQRReturn(privateKey: skR, orderID: pedido)
        var fim: ColdQRReturn.Event = .ignored
        for quadro in caso.quadros.reversed() { fim = leitor.read(quadro) }
        let esperado = try ColdOrderWire.parseResult(hex(caso.escr), orderID: pedido)
        switch (fim, esperado.situation) {
        case (.finished(.signed(let m)), .signed): #expect(m == esperado.messages, "\(caso.nome)")
        case (.finished(.declined), .declined), (.finished(.failed), .error): break
        default: Issue.record("\(caso.nome): \(fim)")
        }
        if let blob = caso.blob, let info = caso.info, let aad = caso.aad {
            #expect(ColdQRReturn.open(blob: hex(blob), privateKey: skR, info: hex(info), aad: hex(aad)) == hex(caso.escr), "\(caso.nome)")
        }
        if refazer, let skE = caso.skE {
            let saida = try GeradorQuadrosQR.gerar(pkR: hex(caso.pkR), skE: hex(skE), pedidoID: pedido, escr: hex(caso.escr))
            #expect(Hex.encode(saida.pkE) == caso.pkE, "\(caso.nome): pkE")
            if let blob = caso.blob { #expect(Hex.encode(saida.blob) == blob, "\(caso.nome): bloco") }
            #expect(saida.quadros == caso.quadros, "\(caso.nome): quadros")
            #expect(saida.versao == caso.versao && saida.modulo == caso.modulo, "\(caso.nome): faixa")
            if let c = caso.c { #expect(saida.c == c, "\(caso.nome): faixa c") }
        }
    }
}
