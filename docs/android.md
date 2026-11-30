# Android

O app Android é o mesmo núcleo do iOS (`Kit/`, em Swift) compilado para Android, com a interface em Kotlin e Jetpack Compose em `Android/`. Tudo que decide (chaves, cofre, endereços, planos de envio, troca e ponte, avisos) roda no núcleo; o Kotlin desenha e passa o que o dono toca.

## Ferramentas

- Swift 6.4.1 aberto (`swiftly install 6.4.1`, em `~/Library/Developer/Toolchains`) e o Swift SDK para Android da mesma versão (`swift sdk install`, o `swift-6.4.1-RELEASE_android`). O Swift do Xcode continua sendo o padrão do terminal: os scripts chamam o aberto pelo caminho.
- NDK r30 em `~/Library/Android/android-ndk-r30`.
- JDK 21 e o SDK do Android (`~/Library/Android/sdk`), com a plataforma 37 e o emulador.
- Um AVD arm64 para testes (o núcleo só existe para arm64-v8a).

## Compilar

```
tools/android/compilar-nucleo.sh debug        # o núcleo, em Android/app/src/main/jniLibs/arm64-v8a
cd Android && ./gradlew assembleDebug          # o app
```

O núcleo de release (`compilar-nucleo.sh` sem argumento) sai sem símbolos de depuração. O Gradle confere o digesto de cada dependência (`Android/gradle/verification-metadata.xml`) e o da própria distribuição (`gradle-wrapper.properties`); dependência nova pede, numa casa do Gradle nova (o cache quente esconde arquivo que falta, como os sete catálogos de 17/11/2026), `GRADLE_USER_HOME=$(mktemp -d) ./gradlew --no-daemon --no-configuration-cache -Pkotlin.compiler.execution.strategy=in-process --write-verification-metadata sha256 -x conferirOrigemDoRelease -x conferirCDoNucleo -x conferirNucleoDeRelease assembleDebug assembleConferencia bundleConferencia bundleRelease assembleRelease`, a revisão do diff (só linhas novas, sem `also-trust`) e a conferência de cada digesto novo em mais de uma fonte e pela assinatura `.asc`.

O tipo de build `conferencia` é o release minificado pelo R8, com outro id (`app.escalibur.wallet.conferencia`) e a chave de depuração: instala ao lado do app de depuração para conferir no emulador o que o R8 faz, sem apagar as carteiras de teste. Como o release, ele recusa empacotar o núcleo de depuração: antes dele, `compilar-nucleo.sh release` (auditoria Android de 31/10/2026). Todo método que o núcleo procura pelo JNI (`Kit/Sources/Android/EscaliburAndroid/Java.swift`) precisa de regra em `Android/app/proguard-rules.pro`; o `tools/verificar.sh` confere.

## Testar

- `tools/android/testar-nucleo.sh` roda os testes do núcleo no emulador.
- O app de depuração aceita `--ez capturas true` (só pelo adb) para tirar a proteção de captura de tela e conferir as telas por `adb exec-out screencap`. Sem ela, `adb emu screenrecord screenshot <arquivo>` pega a tela pelo console do emulador.
- Os avisos (preço, recebimento, ordem limite) rodam pelo JobScheduler, trabalho 4107: `adb shell cmd jobscheduler run -f app.escalibur.wallet 4107` força uma rodada. Os arquivos ficam em `no_backup/vigias` (`adb shell run-as app.escalibur.wallet ls no_backup/vigias`).

## Arquitetura

- **Ponte.** `Nucleo.chamar(metodo, json)` e `Nucleo.chamarComSegredo` (PIN, frase e passphrase em `byte[]`, zerados depois). Cada tela tem o seu retrato no núcleo; o Kotlin nunca guarda segredo em `String`.
- **Rede.** O `HTTPClient` do núcleo usa o `AndroidURLProtocol`, que chama `Rede.kt` (HttpsURLConnection, só TLS 1.2 e 1.3, só as autoridades do sistema). A lista de hosts é a mesma do iOS (`hosts.lock`); o Kotlin não fala com a internet.
- **Cofre.** O `RootKeyVault` e o `WalletVault` do iOS sobre o `KeystoreStore` (`Cofre.kt`): cada item cifrado em AES-GCM pela chave de armazenamento do Android Keystore (TEE, só com o celular desbloqueado), que só nasce com o cofre vazio e nunca é trocada por outra. Quem confere o PIN é a chave HMAC do slot do PIN (StrongBox quando o aparelho tem), um chute de cada vez: desde 26/10/2026 a senha derivada do PIN não entra mais no AAD da chave de armazenamento, que deixava quem tem root testar PINs no TEE sem passar pela chave do slot (o item do formato antigo passa ao novo na primeira abertura certa). A biometria é uma chave RSA invalidada quando muda o cadastro, sempre por operação, com o objeto de cifra. Até 07/11/2026 a `kand.bio` do modo reforçado aceitava a biometria dos últimos 5 segundos, que valiam também para a digital do desbloqueio do celular (com root, abria a camada de fora sem pedido nenhum na tela; Médio 11 da auditoria de 31/10/2026). A chave criada antes disso continua abrindo pelo caminho dela (o `KeyInfo` diz o prazo) até o modo reforçado recriá-la: passar por "Continuar normal" e voltar, o realinhamento da vigia, ou desligar e ligar. Trocar direto entre "Bloquear as carteiras" e "Esperar 24 horas" reaproveita a mesma `kand.bio` e não a recria. Recriar na própria "Bloquear as carteiras" sem trocar de política exigiria uma geração nova da chave (como a `kand.pin.a`/`.b`) e um cabeçalho novo do registro: fica como risco residual, e exige root mais o PIN. A vigia nova do "Esperar 24 horas" não abre sem um segundo pedido: o `init` dela diz se o cadastro mudou (a chave invalidada lança antes de qualquer biometria) e, sem abrir, quem decide é o hash do cadastro, que no Android vem de outra chave invalidada pelo cadastro. No Android o buffer seguro do núcleo (`SecureBytes`) prende as páginas na RAM (`mlock`) e as tira do core dump (`MADV_DONTDUMP`); desde 07/11/2026 os segredos de até 2 KiB ficam numa arena só, travada e com páginas de guarda nas pontas (`LockedArena`), porque a cota de memória travada do Android (64 KiB) acabava no 17º buffer com região própria e o `mlock` falhava em silêncio. O que não cabe segue com região própria, e a falha do `mlock` é contada no núcleo (`LockedArena.lockFailures`), sem aviso na tela nem teste que a leia: em aparelho com RAM Plus, Extensão de memória e afins o swap é um arquivo no flash, e o iOS não tem isso. O bloco de 256 MiB do Argon2 não cabe na cota e fica exposto durante a derivação do PIN; é por isso que o PIN é conferido pela chave HMAC do hardware, e não só pelo Argon2 (auditoria Android de 31/10/2026).
- **Avisos.** `App/Vigias.swift` guarda as moedas dos alertas, as contas do aviso de recebimento e as ordens da CoW numa pasta sem backup, fora dos dados cifrados, aplica as regras do iOS e devolve o que aconteceu; `vigias/Vigia.kt` monta o texto no formato da região e publica a notificação local, com a versão pública na tela bloqueada. A conferência de fundo é um trabalho periódico do JobScheduler (cerca de 1 hora, de volta à agenda depois de reiniciar), sem restrição de rede.
- **Textos.** O Kotlin procura cada frase em português no catálogo do iOS (`Localizable.xcstrings`) e, se não achar, em `Android/app/textos-android.json`. `tools/android/textos.py` lista o que falta; o verificador exige zero.

## O que é diferente do iOS

- Sem confirmação por voz e sem widget.
- Com um serviço de acessibilidade que não veio com o celular ligado, a carteira fica fechada e travada, em qualquer Android e se o serviço se declara ferramenta ou não (17/11/2026): ele lê a tela (até o Android 13, ou declarado ferramenta) ou, sem ler, desenha uma janela por cima dela. O leitor de tela do sistema não fecha nada. A tela fechada diz que as carteiras continuam guardadas, que a Escalibur não pede PIN, senha, passphrase nem palavras enquanto o acesso estiver ligado (a tela da Escalibur que pedir é falsa) e que desinstalar o app as apaga.
- A checagem do aparelho avisa da depuração USB ou por Wi-Fi ligada, até o Android 16: pelo adb, um computador autorizado pode ler a tela e tocar nela. No Android 17 o sistema deixou de contar isso aos apps (a mudança chegou no QPR1): a linha não aparece do 17 em diante, para nunca mostrar uma linha que sempre passa.
- O alarme de atualização não confirmada (docs/seguranca.md §8.6) é só do iOS: a Google Play não tem consulta pública da versão mais nova. A tela "Esta versão está desatualizada" e a obrigatória existem desde 07/11/2026, lendo só a lista assinada: o build que o dono liberou nela com o lançamento em 100% na Play (`versoes.swift liberar-android`).
- Os builds do Android são numerados de 1001 em diante (`versionCode`), para nunca repetir um build do iOS na lista assinada.
- **Modo calculadora** (docs/seguranca.md §2.13, 27/11/2026). O mesmo cofre do iOS (`unlockFromCalculator`, a marca `calc.modo`, os erros que contam e nunca apagam, o apagar pausado), o mesmo motor (`CalculatorMachine`, no `EscaliburCore`, com os 37 casos do protótipo nos testes do Kit) e o mesmo portão dos dígitos (`CalculatorPINGate`). A tela Kotlin (`ui/calculadora/Calculadora.kt`) só manda a tecla ao núcleo (`calculadora.tecla`) e desenha o visor que volta; os dígitos crus de uma tentativa ficam num `SecureBytes` do núcleo (`App/Calculadora.swift`), e o PIN da calculadora nunca passa pelo Java. Diferenças, todas pelo caminho mais restritivo:
  - Não liga junto com o Super Security, nos dois sentidos. No iPhone o bilhete `and.calc` não dá nada novo a quem tem execução de código, porque o Secure Enclave já responde "sim" ou "não" para qualquer senha da `kand.pin`. No Android a `kand.pin` é uma chave HMAC sem senha, que calcula para qualquer entrada e não diz se acertou, e o único embrulho dela fica dentro da camada da biometria: o bilhete seria o primeiro texto conferível fora da biometria, e com root o PIN ficaria adivinhável sem ela. O bilhete nunca é gravado no Android.
  - O ícone é um `activity-alias` da `MainActivity` (`Escalibur`, ligado de fábrica, e `CalcLaranja`, `CalcAzul`, `CalcGrafite`, `CalcClaro`), com o nome neutro "Calculadora" (recurso `calculadora`, nos 12 idiomas). O novo liga na hora; o antigo sai quando o dono deixa o app (`ModoCalculadora.aplicarAoSair`), porque desligar o alias de onde a tarefa abriu pode fechar o app na frente dele; sempre o que fica antes do que sai. O espelho da marca é o arquivo `no_backup/calculadora.icone` (o nome do alias), lido antes de o núcleo carregar e no trabalho de fundo. Os três `intent-filter` do envelope (abrir `application/octet-stream`, abrir `.esclbr` e compartilhar `application/octet-stream`) moram no alias `Escalibur`, e não na `MainActivity`: com o modo ligado, esse alias fica desligado, e o "Abrir com" e o compartilhar do sistema não mostram a Escalibur nem a espada. Enquanto isso, o envelope de fora não abre pelo sistema; abre pelo Escolher arquivo, dentro da carteira. O intent chega à `MainActivity` igual pelo alias (ação, dados e extras), e `EnvelopeRecebido.receber` e `origemDoIntent()` leem o mesmo.
  - Os apps recentes: o FLAG_SECURE deixa a miniatura em branco (não a calculadora, que mostraria os dígitos); o cartão leva o nome "Calculadora" e o ícone escolhido (`setTaskDescription`).
  - Os avisos: a guarda no núcleo (`vigias.conferir`, `vigias.agenda`, `vigias.preparar`, com a marca ou a marca que o cofre não sabe dizer) e no Kotlin (`Vigia.publicar`, `Vigia.conferir`, o trabalho 4107), e a gaveta e a agenda limpas ao ligar.
  - O que o Android não deixa esconder: o rótulo do app em Configurações, Apps, Notificações, Bateria e Armazenamento ("Escalibur Wallet"), o nome do pacote (`app.escalibur.wallet`), a ficha da Google Play, o pedido de biometria do sistema (que pode mostrar o nome e o ícone do app, a conferir no aparelho), a tela fechada da acessibilidade de fora e a tela de celular sem bloqueio (as duas com o nome, e nenhuma abre a carteira). O que cada lançador faz com o ícone da tela inicial ao trocar o alias também é a conferir no aparelho. A abertura do sistema do Android 12 em diante é fixa no tema, a mesma com o modo ligado ou não: desde 28/11/2026 ela é só o fundo, com o ícone transparente (antes mostrava o selo da Escalibur por um instante, por trás da calculadora); o selo animado da abertura do app só aparece sem o modo, e o travar com o modo ligado troca de tela sem esmaecer.


## Release

A chave de upload da Google Play fica em `~/.escalibur/android/upload.jks`, com a senha no Keychain do Mac (conta `escalibur-android`, serviço `escalibur-android-upload`). O item é gravado sem nenhum app de confiança, para cada leitura pedir o ok do dono na tela; sem o `-T ""`, o próprio `/usr/bin/security` entra na lista e qualquer processo deste usuário lê a senha calado (rodada 1 da auditoria 8). No pedido, toque em "Permitir", nunca em "Permitir sempre": esse põe o `security` na lista de volta, calado. O `-U` não troca a lista de um item que já existe: apague o antigo (`/usr/bin/security delete-generic-password -a escalibur-android -s escalibur-android-upload`) e grave de novo, com o `-w` sem valor para a senha não passar por argumento: `/usr/bin/security add-generic-password -T "" -a escalibur-android -s escalibur-android-upload -w`. Os comandos pelo caminho inteiro: um `security` falso na frente do PATH mostraria o mesmo pedido do Keychain (rodada 3). A chave da conta de serviço da Play vai do mesmo jeito (o topo do `tools/android/play.py`). A chave de assinatura do app fica com a Google (Play App Signing); a de upload pode ser trocada pelo suporte da Play se for perdida, mas guarde uma cópia cifrada fora do Mac.

Antes do pacote, a versão e o build do Android entram na lista assinada (docs/release.md, "Autorizar a versão"), no Mac do dono:

```
swift tools/versoes/versoes.swift autorizar 1.0.0 1001 escalibur-mac-1
swift tools/versoes/versoes.swift conferir
```

Depois:

```
tools/android/gerar-aab.sh
```

O script recusa gerar o pacote se a lista assinada que vai dentro do app não autorizar a versão e o build do `build.gradle.kts`. Ele compila o núcleo de release e gera o AAB (`Android/app/build/outputs/bundle/release/app-release.aab`, o que vai para a Play) e um APK de release assinado com a mesma chave.
