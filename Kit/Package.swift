// swift-tools-version: 6.0
//
// O nucleo da Escalibur Wallet.
//
// Quatro modulos Swift, com fronteiras verificadas por script (tools/verificar.sh):
//
//   EscaliburCore     primitivas: buffer seguro, hashes, curvas, Argon2id, BIP-39,
//                     codificacoes e o envelope .esclbr compartilhado com o Escalibur.
//   EscaliburChains   as redes: enderecos, transacoes, validacao do que se assina.
//                     Puro: sem rede e sem chave privada. Diz O QUE assinar.
//   EscaliburKeys     chaveiro, Secure Enclave, derivacao privada e o assinador, que
//                     so aceita um plano validado por EscaliburChains.
//   EscaliburNetwork  provedores, RPC, precos, cotacoes. Nunca ve seed, chave, PIN
//                     ou senha, e nunca importa EscaliburKeys.
//   EscaliburEngines  os motores de envio, troca e historico de cada rede: juntam o
//                     leitor (Network) e o planejador (Chains). Nao depende do modulo de
//                     chaves: nao enxerga chaveiro, Secure Enclave, cofre nem assinador.
//   EscaliburCold     a conversa com a carteira fria (THP: canal, Noise, pareamento, protobuf).
//                     Fala so com o transporte que quem usa injeta; sem rede, sem o modulo de
//                     chaves e sem o de rede. Do aparelho so recebe chave publica, endereco e
//                     assinatura.
//
// As duas bibliotecas em C sao compiladas do fonte, dentro do repositorio, e
// travadas por digesto (secp256k1.lock, argon2.lock). Nenhum pacote remoto.
import PackageDescription

import class Foundation.ProcessInfo

/// Onde o CryptoKit nao existe: o build Android (e o Linux, para conferir).
let foraDaApple: [Platform] = [.android, .linux]

/// O FORTIFY da libc no C vendorizado, fora da Apple (no Xcode ele ja vem ligado). So nos alvos C:
/// por -Xcc ele chegaria ao importador de C do Swift e quebraria o open e o write da bionic
/// (auditoria Android de 31/10/2026, AA-07).
let fortify: [CSetting] = [.define("_FORTIFY_SOURCE", to: "2", .when(platforms: foraDaApple))]
let fortifyCxx: [CXXSetting] = [.define("_FORTIFY_SOURCE", to: "2", .when(platforms: foraDaApple))]

/// As opcoes com que a propria swift-crypto se compila (o Package.swift dela, versao 5.0.1).
let swiftCryptoSettings: [SwiftSetting] = [
    .define("CRYPTO_IN_SWIFTPM"),
    .enableExperimentalFeature("Lifetimes"),
    .enableExperimentalFeature("SourceWarningControl"),
    .enableUpcomingFeature("MemberImportVisibility"),
]

let package = Package(
    name: "EscaliburKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "EscaliburCore", targets: ["EscaliburCore"]),
        .library(name: "EscaliburChains", targets: ["EscaliburChains"]),
        .library(name: "EscaliburKeys", targets: ["EscaliburKeys"]),
        .library(name: "EscaliburNetwork", targets: ["EscaliburNetwork"]),
        .library(name: "EscaliburEngines", targets: ["EscaliburEngines"]),
        .library(name: "EscaliburCold", targets: ["EscaliburCold"]),
    ],
    targets: [
        .target(
            name: "CSecp256k1",
            path: "Sources/CSecp256k1",
            exclude: ["upstream/COPYING"],
            sources: [
                "upstream/src/secp256k1.c",
                "upstream/src/precomputed_ecmult.c",
                "upstream/src/precomputed_ecmult_gen.c",
            ],
            publicHeadersPath: "include",
            cSettings: [
                .define("ENABLE_MODULE_RECOVERY", to: "1"),
                .define("ENABLE_MODULE_EXTRAKEYS", to: "1"),
                .define("ENABLE_MODULE_SCHNORRSIG", to: "1"),
                .define("ECMULT_WINDOW_SIZE", to: "15"),
                .define("COMB_BLOCKS", to: "43"),
                .define("COMB_TEETH", to: "6"),
                .headerSearchPath("upstream"),
                .headerSearchPath("upstream/src"),
                // Enhanced Security no C, que o ajuste do projeto nao alcanca no pacote:
                // -ftrivial-auto-var-init=zero zera toda variavel local na declaracao
                // (contra ler memoria nao inicializada; nao apaga segredo ao sair da
                // funcao), e -ftyped-memory-operations troca malloc e calloc pelo
                // alocador por tipo. Excecao estreita da regra 27 (tools/verificar.sh).
                // So na Apple: o clang do NDK nao conhece o alocador por tipo, e no Android
                // a pilha zerada vai por -Xcc em tools/android/compilar-nucleo.sh.
                .unsafeFlags(["-ftrivial-auto-var-init=zero", "-ftyped-memory-operations"], .when(platforms: [.iOS, .macOS])),
            ] + fortify
        ),
        .target(
            name: "CArgon2",
            path: "Sources/CArgon2",
            exclude: ["LICENSE.txt"],
            // escalibur_blake2b.c nao e do Argon2: so expoe o BLAKE2b de referencia ao Swift.
            sources: ["argon2.c", "core.c", "encoding.c", "ref.c", "thread.c", "blake2/blake2b.c", "escalibur_blake2b.c"],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("."),
                // As mesmas duas flags do CSecp256k1, mais -O3: o arm64e custa cerca de
                // 6,5% de ciclos no Argon2 em -Os, e o -O3 compensa e ainda ganha uns 15%,
                // com a mesma saida (vetores do Argon2 nos testes).
                .unsafeFlags(["-O3", "-ftrivial-auto-var-init=zero", "-ftyped-memory-operations"], .when(platforms: [.iOS, .macOS])),
            ] + fortify
        ),
        // A swift-crypto da Apple (Sources/SwiftCrypto, travada por digesto em swift-crypto.lock),
        // fora das plataformas Apple: o mesmo CryptoKit, sobre a BoringSSL, para o build Android.
        // No iOS e no macOS o nucleo usa o CryptoKit do sistema; ali a BoringSSL compila so para
        // a conferencia ML-DSA-87 da lista de versoes (EscaliburCore/Release, 03/12/2026).
        .target(
            name: "CCryptoBoringSSL",
            path: "Sources/SwiftCrypto/CCryptoBoringSSL",
            exclude: ["hash.txt", "CMakeLists.txt", "PrivacyInfo.xcprivacy",
                      "crypto/bio/connect.cc", "crypto/bio/socket_helper.cc", "crypto/bio/socket.cc"],
            cSettings: fortify,
            cxxSettings: fortifyCxx
        ),
        .target(
            name: "CXKCP",
            path: "Sources/SwiftCrypto/CXKCP",
            exclude: ["CMakeLists.txt", "PrivacyInfo.xcprivacy", "vendored-sources.txt"],
            cSettings: [
                .define("XKCP_has_KeccakP1600"),
                .headerSearchPath("include"), .headerSearchPath("high"), .headerSearchPath("low"),
                .headerSearchPath("low/KeccakP-1600"), .headerSearchPath("low/common"), .headerSearchPath("common"),
            ] + fortify
        ),
        .target(
            name: "CXKCPShims",
            dependencies: ["CXKCP"],
            path: "Sources/SwiftCrypto/CXKCPShims",
            exclude: ["CMakeLists.txt", "PrivacyInfo.xcprivacy"],
            cSettings: fortify
        ),
        .target(
            name: "CryptoBoringWrapper",
            dependencies: ["CCryptoBoringSSL"],
            path: "Sources/SwiftCrypto/CryptoBoringWrapper",
            exclude: ["CMakeLists.txt", "PrivacyInfo.xcprivacy"],
            swiftSettings: swiftCryptoSettings
        ),
        .target(
            name: "Crypto",
            dependencies: [
                .target(name: "CCryptoBoringSSL", condition: .when(platforms: foraDaApple)),
                .target(name: "CryptoBoringWrapper", condition: .when(platforms: foraDaApple)),
                .target(name: "CXKCP", condition: .when(platforms: foraDaApple)),
                .target(name: "CXKCPShims", condition: .when(platforms: foraDaApple)),
            ],
            path: "Sources/SwiftCrypto/Crypto",
            exclude: ["vendored-sources.txt", "CMakeLists.txt", "PrivacyInfo.xcprivacy",
                      "Signatures/BoringSSL/MLDSA_boring.swift.gyb", "KEM/BoringSSL/MLKEM_boring.swift.gyb"],
            swiftSettings: swiftCryptoSettings
        ),
        .target(
            name: "EscaliburCore",
            dependencies: [
                // A BoringSSL tambem no iPhone e no Mac desde 03/12/2026, so para conferir a assinatura ML-DSA-87 da lista de
                // versoes (Release/MLDSA87Verifier.swift): o CryptoKit so traz ML-DSA no iOS 26, e o app vai do 17.
                "CSecp256k1", "CArgon2", "CCryptoBoringSSL",
                .target(name: "Crypto", condition: .when(platforms: foraDaApple)),
            ],
            path: "Sources/EscaliburCore",
            resources: [.copy("Resources/Wordlists"), .copy("Resources/Forca")]
        ),
        .target(
            name: "EscaliburChains",
            dependencies: ["EscaliburCore"],
            path: "Sources/EscaliburChains"
        ),
        .target(
            name: "EscaliburKeys",
            dependencies: ["EscaliburCore", "EscaliburChains", .target(name: "Crypto", condition: .when(platforms: foraDaApple))],
            path: "Sources/EscaliburKeys"
        ),
        .target(
            name: "EscaliburNetwork",
            dependencies: ["EscaliburCore", "EscaliburChains", .target(name: "Crypto", condition: .when(platforms: foraDaApple))],
            path: "Sources/EscaliburNetwork"
        ),
        .target(
            name: "EscaliburEngines",
            dependencies: ["EscaliburCore", "EscaliburChains", "EscaliburNetwork"],
            path: "Sources/EscaliburEngines"
        ),
        .target(
            name: "EscaliburCold",
            dependencies: ["EscaliburCore", "EscaliburChains", .target(name: "Crypto", condition: .when(platforms: foraDaApple))],
            path: "Sources/EscaliburCold"
        ),
        .testTarget(
            name: "EscaliburCoreTests",
            dependencies: ["CCryptoBoringSSL", "EscaliburCore", .target(name: "Crypto", condition: .when(platforms: foraDaApple))],
            path: "Tests/EscaliburCoreTests",
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "EscaliburChainsTests",
            dependencies: ["EscaliburChains", .target(name: "Crypto", condition: .when(platforms: foraDaApple))],
            path: "Tests/EscaliburChainsTests",
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "EscaliburKeysTests",
            dependencies: ["EscaliburKeys", .target(name: "Crypto", condition: .when(platforms: foraDaApple))],
            path: "Tests/EscaliburKeysTests"
        ),
        .testTarget(
            name: "EscaliburNetworkTests",
            dependencies: ["CCryptoBoringSSL", "EscaliburNetwork", .target(name: "Crypto", condition: .when(platforms: foraDaApple))],
            path: "Tests/EscaliburNetworkTests",
            resources: [.copy("Fixtures"), .copy("FixturesB"), .copy("FixturesSolana")]
        ),
        .testTarget(
            name: "EscaliburEnginesTests",
            dependencies: ["EscaliburEngines", "EscaliburKeys", .target(name: "Crypto", condition: .when(platforms: foraDaApple))],
            path: "Tests/EscaliburEnginesTests",
            resources: [.copy("Fixtures")]
        ),
        // O modulo de chaves entra so aqui, no teste, para conferir que o aparelho e a carteira quente dao o
        // mesmo endereco para a frase de teste publica.
        .testTarget(
            name: "EscaliburColdTests",
            dependencies: ["EscaliburCold", "EscaliburKeys", .target(name: "Crypto", condition: .when(platforms: foraDaApple))],
            path: "Tests/EscaliburColdTests"
        ),
    ],
    // A BoringSSL tem arquivos C++.
    cxxLanguageStandard: .cxx17
)

// Build Android (ESCALIBUR_ANDROID=1): a ponte com o app Android (Kotlin), pelo JNI, a
// biblioteca que vai dentro do APK. O modulo de chaves e o mesmo do iOS; o chaveiro e o Secure
// Enclave dele dao lugar ao Keystore do Android, implementado na ponte.
if ProcessInfo.processInfo.environment["ESCALIBUR_ANDROID"] != nil {
    package.targets += [
        .target(name: "CJNI", path: "Sources/Android/CJNI"),
        .target(
            name: "EscaliburAndroid",
            dependencies: ["CJNI", "EscaliburCore", "EscaliburChains", "EscaliburKeys", "EscaliburNetwork", "EscaliburEngines"],
            path: "Sources/Android/EscaliburAndroid"
        ),
    ]
    package.products += [.library(name: "EscaliburAndroid", type: .dynamic, targets: ["EscaliburAndroid"])]
    // Os testes da carteira fria ficam de fora do Android: a fria e so do iPhone, e os testes dela usam os soquetes do
    // Darwin (a ponte com o emulador do aparelho) e a leitura de foto do iOS. Com eles no pacote, o
    // `swift build --build-tests` do tools/android/testar-nucleo.sh nao compilava, e o gerar-aab.sh parava nos vetores de
    // derivacao antes de montar o AAB (01/12/2026). No Mac e no CI eles rodam como sempre.
    package.targets.removeAll { $0.name == "EscaliburColdTests" }
}
