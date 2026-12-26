#!/bin/bash -p
# Roda os testes do nucleo (Core, Chains, Network) num Android de verdade: o emulador ou o
# aparelho ligado pelo adb.
#
#   tools/android/testar-nucleo.sh                       os tres
#   tools/android/testar-nucleo.sh EscaliburNetworkTests
#   tools/android/testar-nucleo.sh --derivacao           so os vetores da frase ao endereco, no
#                                                        nucleo otimizado como o da loja (trava do gerar-aab.sh)
#
# O Android troca o CommonCrypto pela BoringSSL, o CryptoKit pela swift-crypto e o NFKD da Apple pelo
# da Foundation de fora da Apple. Os vetores BIP-32, SLIP-10, Icarus e de endereco por rede tem de
# passar aqui tambem: divergir seria gerar enderecos que o mesmo papel nao reabre em outro lugar
# (revisao de blockchain de 26/10/2026).
#
# Os testes sao compilados com a biblioteca do Swift dinamica (o modulo Testing nao existe na
# estatica) e vao para /data/local/tmp/escalibur-<processo da rodada>, apagada no fim, com as .so
# do Swift SDK e a libc++ do NDK. Os
# arquivos de teste que os testes leem do repositorio vao junto, num tar; ESCALIBUR_RAIZ diz onde
# eles ficaram no aparelho (CaminhoDoRepositorio.swift).
set -euo pipefail
# O ambiente da loja (revisao da decima terceira passada da auditoria de 03/11/2026): o bash do sistema em modo privilegiado,
# sem funcao herdada nem BASH_ENV, e o resto so por lista de permitidos. Quem chama `bash script` para aqui, numa expansao
# que nenhuma funcao troca. Fora da lista, o script nasce de novo com o ambiente limpo: a pasta do usuario pelo servico de
# diretorio (e nao pelo HOME), o PATH do sistema, que o SIP protege, e o git sem configuracao de fora, sem fsmonitor e sem
# hooks. CDPATH, as variaveis do Perl, do compilador e do Java ficam todas de fora.
# O git, o Python, o swift e o xcodebuild de /usr/bin escolhem o programa de verdade pelo cache do xcrun, que fica
# na pasta temporaria do usuario: cada script comeca com um cache novo e vazio (xcrun_db), resolvido de novo pelo Xcode,
# que e do root (checagem final de 16/11/2026, rodada 3 da revisao de seguranca).
case "$-" in *p*) ;; *) _sem_p=; : "${_sem_p:?rode pelo caminho do script, e nao por bash script}" ;; esac
casa=$(/usr/bin/dscl . -read "/Users/$(/usr/bin/id -un)" NFSHomeDirectory | /usr/bin/sed -n 's/^NFSHomeDirectory: //p')
limpo=true
for variavel in $(compgen -e); do
    case "$variavel" in
        HOME|PATH|TMPDIR|USER|LOGNAME|LANG|TERM|PWD|OLDPWD|SHLVL|_|GIT_CONFIG_NOSYSTEM|GIT_CONFIG_GLOBAL|GIT_NO_REPLACE_OBJECTS|GIT_CONFIG_COUNT|GIT_CONFIG_KEY_0|GIT_CONFIG_VALUE_0|GIT_CONFIG_KEY_1|GIT_CONFIG_VALUE_1|xcrun_db) ;;
        *) limpo=false ;;
    esac
done
[ -n "$casa" ] && [ "${HOME:-}" = "$casa" ] && [ "$PATH" = /usr/bin:/bin:/usr/sbin:/sbin ] && [ "${LANG:-}" = en_US.UTF-8 ] \
    && [ "${TMPDIR:-}" = "$(/usr/bin/getconf DARWIN_USER_TEMP_DIR)" ] \
    && [ "${GIT_CONFIG_NOSYSTEM:-}" = 1 ] && [ "${GIT_CONFIG_GLOBAL:-}" = /dev/null ] && [ "${GIT_NO_REPLACE_OBJECTS:-}" = 1 ] \
    && [ "${GIT_CONFIG_COUNT:-}" = 2 ] && [ "${GIT_CONFIG_KEY_0:-}" = core.fsmonitor ] && [ "${GIT_CONFIG_VALUE_0:-}" = false ] \
    && [ "${GIT_CONFIG_KEY_1:-}" = core.hooksPath ] && [ "${GIT_CONFIG_VALUE_1:-}" = /dev/null ] \
    && [ -n "${xcrun_db:-}" ] && [ "${xcrun_db#"$(/usr/bin/getconf DARWIN_USER_TEMP_DIR)"escalibur-xcrun.}" != "$xcrun_db" ] && [ ! -e "$xcrun_db" ] \
    || limpo=false
[ -n "$casa" ] || { echo "a pasta do usuario nao veio do servico de diretorio" >&2; exit 1; }
$limpo || exec /usr/bin/env -i HOME="$casa" USER="$(/usr/bin/id -un)" LOGNAME="$(/usr/bin/id -un)" \
    PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="$(/usr/bin/getconf DARWIN_USER_TEMP_DIR)" LANG=en_US.UTF-8 TERM="${TERM:-dumb}" \
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_NO_REPLACE_OBJECTS=1 GIT_CONFIG_COUNT=2 \
    GIT_CONFIG_KEY_0=core.fsmonitor GIT_CONFIG_VALUE_0=false GIT_CONFIG_KEY_1=core.hooksPath GIT_CONFIG_VALUE_1=/dev/null \
    xcrun_db="$(/usr/bin/mktemp -d "$(/usr/bin/getconf DARWIN_USER_TEMP_DIR)escalibur-xcrun.XXXXXX")/xcrun_db" \
    /bin/bash -p "$0" "$@"
cd "$(dirname "$0")/../.."
K=$PWD
# Os logs e o pacote dos testes ficam em build/, que a copia limpa da loja nao tem (o gerar-aab.sh roda os vetores
# antes do compilar-nucleo.sh, que era quem criava a pasta).
mkdir -p build

SWIFT=~/Library/Developer/Toolchains/swift-6.4.1-RELEASE.xctoolchain/usr/bin/swift
# O NDK e sempre o r30 da pasta de sempre, como no compilar-nucleo.sh.
export ANDROID_NDK_HOME="$HOME/Library/Android/android-ndk-r30"
ADB=$HOME/Library/Android/sdk/platform-tools/adb
SDK_LIBS=~/Library/org.swift.swiftpm/swift-sdks/swift-6.4.1-RELEASE_android.artifactbundle/swift-android/swift-resources/usr/lib/swift-aarch64/android
NDK_LIBS=$(ls -d "$ANDROID_NDK_HOME"/toolchains/llvm/prebuilt/*/sysroot/usr/lib/aarch64-linux-android | head -1)
# Uma pasta por rodada: outra rodada no mesmo aparelho, ao mesmo tempo, nao troca os runners desta (revisao de
# seguranca de 05/11/2026).
D=/data/local/tmp/escalibur-$$
CONFIG=debug
FILTRO=""
if [ "${1:-}" = "--derivacao" ]; then
    shift
    set -- EscaliburCoreTests EscaliburKeysTests
    # A arena travada e a NFKC por trechos da senha do envelope tambem no nucleo otimizado (revisao de 07/11/2026).
    FILTRO="Mnemonic|BIP39|Derivation|DeriveAllChains|AddressVector|Signer|SigningSelfTest|ChunkedNFKC|SecureBytesTests"
    # Os vetores no nucleo otimizado como o da loja (-O), e nao no de depuracao: uma divergencia no NFKD, no BIP-32 ou no
    # endereco que so aparecesse com o otimizador sairia na loja (decima segunda passada da auditoria de 03/11/2026). O
    # modulo Testing pede a biblioteca do Swift dinamica, e o `@testable`, o -enable-testing.
    CONFIG=release
fi
PASTA=build/android-kit-testes$([ "$CONFIG" = release ] && echo -release || true)
P=$K/$PASTA/out/Products/$([ "$CONFIG" = release ] && echo Release || echo Debug)-android-aarch64
TESTES=("${@:-EscaliburCoreTests EscaliburChainsTests EscaliburNetworkTests}")
read -r -a TESTES <<< "${TESTES[*]}"

# O adb e o do Google (revisao de seguranca da checagem final de 16/11/2026): no gerar-aab.sh ele roda antes da
# conferencia do JDK e do SDK.
/usr/bin/codesign --verify --strict \
    -R='identifier "adb" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "EQHXZ8M8AV"' "$ADB" \
    || { echo "o adb nao tem a assinatura do Google: nada foi rodado" >&2; exit 1; }
"$ADB" get-state > /dev/null || { echo "nenhum Android no adb (ligue o emulador)" >&2; exit 1; }

# O toolchain Swift, o Swift SDK e o NDK conferidos antes de rodar, como no compilar-nucleo.sh, e nao so depois dele: no
# gerar-aab.sh os vetores rodam primeiro, e um binario trocado rodaria aqui sem conferencia nenhuma (checagem final de
# 16/11/2026, rodada 3 da revisao de seguranca). Os digestos so nos vetores da loja (o mesmo nucleo otimizado), como la.
TOOLCHAIN=~/Library/Developer/Toolchains/swift-6.4.1-RELEASE.xctoolchain
NDK_BIN="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/darwin-x86_64"
for binario in swift swift-build swift-driver swift-frontend clang ld.lld; do
    codesign --verify --strict -R='anchor apple generic and certificate leaf[subject.OU] = "V9AUD2URP3"' "$TOOLCHAIN/usr/bin/$binario" 2>/dev/null \
        || { echo "o $binario do toolchain nao tem a assinatura da Swift Open Source" >&2; exit 1; }
done
for binario in clang ld.lld llvm-strip; do
    codesign --verify --strict -R='anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV"' "$NDK_BIN/bin/$binario" 2>/dev/null \
        || { echo "o $binario do NDK nao tem a assinatura do Google" >&2; exit 1; }
done
arvore() {
    python3 -I - "$1" <<'PY'
import hashlib, os, sys
raiz = sys.argv[1]
entradas = []
for pasta, subpastas, arquivos in os.walk(raiz):
    for nome in subpastas + arquivos:
        caminho = os.path.join(pasta, nome)
        relativo = os.path.relpath(caminho, raiz)
        if "__pycache__" in relativo.split(os.sep) or nome.endswith(".pyc"):
            continue
        if os.path.islink(caminho):
            entradas.append(f"L {relativo} {os.readlink(caminho)}")
        elif os.path.isfile(caminho):
            h = hashlib.sha256()
            with open(caminho, "rb") as arquivo:
                for bloco in iter(lambda: arquivo.read(1 << 20), b""):
                    h.update(bloco)
            entradas.append(f"F {relativo} {os.stat(caminho).st_mode & 0o7777:o} {h.hexdigest()}")
total = hashlib.sha256()
for entrada in sorted(entradas):
    total.update(entrada.encode("utf-8", "surrogateescape") + b"\n")
print(total.hexdigest())
PY
}
if [ "$CONFIG" = release ]; then
    [ "$(arvore "$TOOLCHAIN/usr")" = 44ce03df2d41af82411e4b180b5fb43327b8dee1a02e85b9b31ac4cea3748248 ] \
        && [ "$(arvore ~/Library/org.swift.swiftpm/swift-sdks/swift-6.4.1-RELEASE_android.artifactbundle)" = 938fe76a23621545eac3c4ed89652def09a23e34c87229ecb8c8b4a12ab70972 ] \
        && [ "$(arvore "$NDK_BIN")" = 7a6b0d0cca6c0efbf81f23f6f30b78cb921fd8970c023b9411402a9ef3ed8dfe ] \
        || { echo "o toolchain, o Swift SDK ou o NDK nao sao os conferidos (o digesto da arvore mudou)" >&2; exit 1; }
fi

compilar_testes() {
    (cd Kit && env -i HOME="$HOME" PATH="$PATH" TMPDIR="$(getconf DARWIN_USER_TEMP_DIR)" ESCALIBUR_ANDROID=1 \
        ANDROID_NDK_HOME="$ANDROID_NDK_HOME" "$SWIFT" build --build-tests "$@" --swift-sdk swift-6.4.1-RELEASE_android -c "$CONFIG" \
        $([ "$CONFIG" = release ] && echo -Xswiftc -enable-testing || true) \
        --triple aarch64-unknown-linux-android28 --scratch-path "../$PASTA" >> ../build/android-testes.log 2>&1)
}
# O build em paralelo as vezes derruba um swift-frontend dos testes otimizados sem mensagem nenhuma (26/12/2026: cinco
# vezes seguidas no Android 1022, com memoria e disco folgados; o mesmo comando sozinho, ou um trabalho por vez, passa).
# Mais duas tentativas, aproveitando o que ja compilou, a ultima com um trabalho por vez. Os testes continuam obrigatorios.
mkdir -p build && : > build/android-testes.log
compilar_testes || compilar_testes || compilar_testes -j 1 \
    || { echo "a compilacao dos testes falhou (build/android-testes.log)" >&2; grep error: build/android-testes.log | head >&2; exit 1; }

# A pasta do aparelho comeca vazia, e cada teste tem o runner desta compilacao: um runner ou uma biblioteca de rodada
# anterior (outro commit, ou a depuracao) rodaria no lugar e passaria os vetores sem o nucleo deste build (revisao de
# seguranca de 05/11/2026).
for t in "${TESTES[@]}"; do
    [ -x "$P/$t-test-runner" ] || { echo "a compilacao nao gerou o $t-test-runner" >&2; exit 1; }
done
trap '"$ADB" shell "rm -rf $D" > /dev/null 2>&1 || true' EXIT
"$ADB" shell "rm -rf $D && mkdir -p $D"
"$ADB" push -q "$SDK_LIBS"/*.so "$NDK_LIBS/libc++_shared.so" "$D/"
(cd "$P" && "$ADB" push -q ./*-test-runner ./*Tests.so "$D/" && for b in *.bundle; do "$ADB" push -q "$b" "$D/"; done)

# As respostas gravadas da rede do teste de interface (rede-gravada, 412 KB) vao junto: a busca da troca do Engines as le
# (TradeChainSearchTests, 11/12/2026).
tar --exclude="*.mp4" --exclude="Moeda3D" -czf build/repo-teste.tgz Kit/Tests Kit/Sources site/versoes.json project.yml App/EscaliburWallet \
    App/EscaliburWalletUITests/Fixtures/rede-gravada
"$ADB" push -q build/repo-teste.tgz "$D/"
"$ADB" shell "cd $D && rm -rf repo && mkdir repo && tar -xzf repo-teste.tgz -C repo && rm repo-teste.tgz"
rm build/repo-teste.tgz
# A casa dos testes, gravavel e dentro da pasta da rodada (10/12/2026): o adb shell vem com HOME=/, e a Foundation de fora da
# Apple poe o Caches em $HOME/.cache (ou em XDG_CACHE_HOME). Os testes das logos guardadas (ImageLoader.storeLogo) caiam em
# /.cache, so leitura. No app o nucleo nao guarda logo no disco: quem guarda e o Kotlin, no no_backup do app (Marcas.kt).
"$ADB" shell "mkdir -p $D/casa/.cache"

falhou=0
for t in "${TESTES[@]}"; do
    L=build/android-$t.log
    E=build/android-$t-eventos.jsonl
    filtro=""
    # Nos vetores, o fluxo de eventos do swift-testing tambem: e por ele que o pulado, o cancelado e a falha conhecida
    # aparecem, inclusive o caso cancelado de um teste com argumentos, que o texto mostra como passado.
    [ -n "$FILTRO" ] && filtro="--filter '$FILTRO' --event-stream-output-path $D/eventos-$t.jsonl --event-stream-version 6.4"
    "$ADB" shell "cd $D && HOME=$D/casa XDG_CACHE_HOME=$D/casa/.cache ESCALIBUR_RAIZ=$D/repo ESCALIBUR_RAIZ_MAC=$K LD_LIBRARY_PATH=$D ./$t-test-runner --testing-library swift-testing $filtro 2>&1" > "$L" 2>&1 || falhou=1
    echo "== $t: $(tail -1 "$L" | sed 's/\x1b\[[0-9;]*m//g' | cut -c1-120)"
    # O runner que para no meio (um fatalError, um sinal) deixa so "Trap" na ultima linha, e o resto da suite nem roda.
    ultima=$(tail -1 "$L" | sed 's/\x1b\[[0-9;]*m//g')
    case "$ultima" in
        *"Test run with "*) ;;
        *) echo "== $t: o runner parou antes do fim: $(sed 's/\x1b\[[0-9;]*m//g' "$L" | grep -m1 -E 'Fatal error|fatal error|Signal|signal' | cut -c1-200 || true)" >&2; falhou=1 ;;
    esac
    grep "recorded an issue" "$L" | sed 's/\x1b\[[0-9;]*m//g' | cut -c1-260 | head -10 || true
    # Os vetores rodaram todos: uma suite renomeada deixava o filtro vazio, e "0 testes passaram" contava como verde
    # (decima terceira passada). Vetor novo pede atualizar o numero aqui.
    if [ -n "$FILTRO" ]; then
        esperado=0
        # 17 desde 20/11/2026: o alarme do sorteio (SecureBytesTests) roda tambem no nucleo otimizado do Android.
        if [ "$t" = EscaliburCoreTests ]; then esperado=17; fi
        if [ "$t" = EscaliburKeysTests ]; then esperado=40; fi
        sed 's/\x1b\[[0-9;]*m//g' "$L" | grep -qE "Test run with $esperado tests? in [0-9]+ suites? passed" \
            || { echo "== $t: nao rodaram os $esperado vetores esperados" >&2; falhou=1; }
        # O swift-testing conta o teste pulado, o cancelado e o de falha conhecida no total que passou: nos vetores,
        # nenhum dos tres. Pelo fluxo de eventos, que precisa chegar inteiro ate o fim da rodada; o texto fica como
        # segunda trava, direto no arquivo (sem pipe: com pipefail, o grep -q que acha cedo mata o sed e a conferencia
        # passaria). Revisao de seguranca de 05/11/2026.
        rm -f "$E"
        "$ADB" pull "$D/eventos-$t.jsonl" "$E" > /dev/null 2>&1 || true
        python3 -I - "$E" <<'PY' || { echo "== $t: um vetor foi pulado, cancelado ou marcado como falha conhecida, ou a rodada nao terminou" >&2; falhou=1; }
import json, sys
ruins = {"testSkipped", "testCancelled", "testCaseCancelled"}
terminou = False
try:
    linhas = open(sys.argv[1], encoding="utf-8").read().splitlines()
except OSError:
    sys.exit(1)
for linha in linhas:
    if not linha.strip():
        continue
    registro = json.loads(linha)
    if registro.get("kind") != "event":
        continue
    evento = registro["payload"]
    if evento.get("kind") in ruins:
        sys.exit(1)
    if evento.get("kind") == "issueRecorded":
        sys.exit(1)
    if evento.get("kind") == "runEnded":
        terminou = True
sys.exit(0 if terminou else 1)
PY
        if grep -qiE "skipped|known issue|cancell?ed" "$L"; then
            echo "== $t: um vetor foi pulado, cancelado ou marcado como falha conhecida" >&2; falhou=1
        fi
    fi
done
exit $falhou
