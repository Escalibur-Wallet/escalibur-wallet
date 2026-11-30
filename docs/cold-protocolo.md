# Escalibur Cold: o protocolo com o iPhone (THP)

Lote 1 do lado iPhone (24/11/2026). Firmware: `~/projects/escalibur-cold/firmware` (trezor-firmware `core/v2.13.1`,
branch `escalibur`). Abaixo, `spec` = `docs/common/thp/specification.md` do firmware; os outros caminhos sao relativos
a `firmware/`. Codigo do app: `Kit/Sources/EscaliburCold`.

## 1. Camadas

| Camada | O que faz | Onde no firmware | Onde no Kit |
|---|---|---|---|
| L1 transporte | pacotes de tamanho fixo, em ordem, sem garantia de entrega | spec:99-134 | `ColdTransport` (injetado) |
| L2 THP | canal, corte em pacotes, CRC, alocacao, ACK e retransmissao | spec:136-435; `rust/trezor-thp/src` | `Transport/THPFrame.swift`, `Device/ColdDevice+Link.swift` |
| L3 canal seguro | handshake Noise XX, pareamento, credencial | spec:437-1309; `core/src/apps/thp/pairing.py` | `Crypto/`, `Device/ColdDevice.swift`, `ColdDevice+Pairing.swift` |
| L4 aplicacao | sessao (1 byte) + tipo (2 bytes BE) + protobuf v2 | `docs/common/thp/sessions.md:7-13` | `Messages/` |

## 2. L2: pacote, canal, CRC

- Pacote de inicio: controle (1), canal (2, BE), tamanho (2, BE, inclui o CRC), dados; continuacao: `0x80`, canal,
  dados; o ultimo completado com zeros (spec:172-193).
- CRC-32-IEEE (0xEDB88320) sobre controle, canal, tamanho e dados, 4 bytes BE no fim (spec:220-233).
- Bytes de controle (spec:148-163): `0x40` pedido de canal, `0x41` resposta, `0x42` erro, `0x43/0x44` ping/pong,
  `0x3F` codec v1, `0010X000` ACK, `000XX000..000XX100` handshake 1 a 4 e transporte cifrado. Bit `0x10` = sequencia,
  `0x08` = bit de ACK.
- Alocacao: nonce de 8 bytes no canal `0xFFFF`; a resposta traz o nonce, o canal novo (2 bytes) e o
  `ThpDeviceProperties` (spec:245-271). Esse protobuf e tambem o prologo do Noise.
- Erros: 1 ocupado, 2 canal nao alocado, 3 decifra falhou, 5 aparelho bloqueado (spec:293-306).
- O aparelho fala THP so: o codec v1 leva `Failure(InvalidProtocol)` fixo (`rust/trezor-thp/src/channel/device.rs:32`).
- Limites: 4 canais abrindo e 10 abertos, compartilhados (`core/embed/rust/src/thp/mod.rs:43-44`); propriedades ate
  64 bytes e credencial ate 128 (`rust/trezor-thp/src/channel/mod.rs:26-27`).

### ACK e retransmissao (bit alternado)

- Toda mensagem de handshake e de transporte cifrado leva bit de sequencia e espera o ACK com o mesmo bit; quem
  recebe repetida manda o ACK de novo e descarta (spec:325-421).
- O aparelho retransmite em 200 ms ate ~3,5 s, ate 50 vezes (`rust/trezor-thp/src/channel/mod.rs:916-927`).
- **ACK piggybacking**: liga se o host manda o HandshakeInitiationRequest com o bit de ACK em 1
  (`rust/trezor-thp/src/channel/device.rs:367-370`). O Kit NAO liga: fica no modo meio-duplex da versao 2.0, em que o
  aparelho recusa mensagem nova do host enquanto a dele nao recebeu ACK (`channel/mod.rs:330-336`). Mais pacotes no
  Bluetooth, nenhuma ambiguidade. Pode ligar depois, medido.
- No Kit: espera 500 ms pelo ACK, +30% por tentativa ate 2 s, 20 tentativas (como o trezorlib, `python/src/trezorlib/thp/channel.py:53-54`);
  "ocupado" espera 0 a 500 ms sorteados (spec:304, 434). Uma mensagem nova do aparelho no lugar do ACK conta como
  recebimento e fica guardada.

## 3. L3: handshake

- Padrao `Noise_XX_25519_AESGCM_SHA256`, prologo = `ThpDeviceProperties` codificado (spec:465, 541, 599-600;
  `rust/trezor-thp/src/channel/noise.rs:86-104, 179-190`). Nonce AES-GCM = 4 bytes zero + contador 64 bits BE. HKDF de duas
  saidas com HMAC-SHA-256 (spec:543-548).
- Mensagem 1: chave efemera do host + 1 byte `try_to_unlock` (spec:497-500). Mensagem 2 (96 bytes): efemera do aparelho,
  estatica **mascarada** cifrada, tag (spec:506-510). Mensagem 3: estatica do host cifrada + payload cifrado
  `ThpHandshakeCompletionReqNoisePayload { host_pairing_credential }` (spec:516-527). Mensagem 4: 1 byte de estado
  cifrado com a chave de resposta, nonce 0 (spec:631-634).
- Mascara: `X25519(SHA-256(estatica || efemera), estatica)` (spec:467, 604-611; `noise.rs:206-215, 268-290`). Para o host
  e um XX comum; a estatica de verdade so serve para achar a credencial (spec:683; `ColdPairingRecord.matches`).
- Estado: 0 sem pareamento, 1 pareado, 2 pareado sem confirmacao (substituicao de canal, spec:1313-1329;
  `core/embed/rust/src/thp/mod.rs:494, 828`).
- Depois: chave de pedido para o host cifrar, chave de resposta para decifrar, contadores 0 e 1 (spec:706-709).
- Aparelho bloqueado: sem `try_to_unlock` responde erro 5; com ele mostra o PIN e o handshake espera (spec:302, 500).

## 4. Pareamento (so codigo digitado)

- Metodos de producao: **so CodeEntry**. SkipPairing, NFC e QR so com `__debug__` (emulador)
  (`core/src/trezor/wire/thp/__init__.py:41-61`; spec:731).
- Fluxo (spec:1088-1162; `core/src/apps/thp/pairing.py`):
  1. `ThpPairingRequest(host, app)` -> tela "Permitir...?" com ButtonRequest `thp_pairing_request` -> `ThpPairingRequestApproved` (`pairing.py:99-123`).
  2. `ThpSelectMethod(CodeEntry)` -> `ThpCodeEntryCommitment` = SHA-256 de um segredo de 16 bytes (`pairing.py:231-239`).
  3. `ThpCodeEntryChallenge` (16 bytes do host) -> codigo = SHA-256(0x02 || hash do handshake || segredo || desafio)
     mod 10^6; o aparelho mostra o codigo e manda a chave CPace (`pairing.py:242-260`).
  4. CPace255 (draft-irtf-cfrg-cpace, X25519 + SHA-512, gerador por Elligator 2) com o codigo como PRS e o hash do
     handshake como CI (spec:867, 988-997, 1038-1045). O host manda `ThpCodeEntryCpaceHostTag(chave, SHA-256(segredo
     CPace))`; codigo errado = DataError "Unexpected Code Entry Tag" (`pairing.py:296-322`).
  5. `ThpCodeEntrySecret` -> o host confere o compromisso e recalcula o codigo (spec:1017-1020).
- O Kit implementa o Elligator 2 (corpo 2^255-19 em tempo constante, `Crypto/Field25519.swift`), porque o CryptoKit
  nao expoe a aritmetica do corpo; o X25519 e o do CryptoKit.

## 5. Credencial de reconexao

- `ThpCredentialRequest(estatica do host, autoconnect=false)` -> `ThpCredentialResponse(estatica do aparelho,
  credencial)` (spec:1172-1182; `pairing.py:393-453`). Credencial = `ThpPairingCredential{metadados, HMAC}` com chave do
  aparelho derivada do segredo do aparelho e de um contador (`core/src/apps/thp/credential_manager.py:23-85`); nomes do
  host e do app cortados em 40 bytes (`:59-71`). Opaca para o host.
- Na volta: a credencial vai no payload da mensagem 3; aceita -> fase de credencial, e o `ThpEndRequest` mostra
  "Conectar?" (ButtonRequest `thp_connection_request`) salvo autoconnect ou substituicao de canal (`pairing.py:183-207`).
- Invalidar: o aparelho so invalida todas de uma vez (contador, spec:1224-1226). Recusada = estado 0: o Kit apaga a
  guardada e pareia de novo.
- O app guarda `(estatica do aparelho, chave privada estatica do host, credencial)`: a chave privada e segredo
  (`ColdCredentialStore`, so interface; no app, Keychain do proprio aparelho, sem iCloud).
- Decisao do Kit: nunca pede `autoconnect` (confirmacao no aparelho a cada conexao nova). Ver decisoes do dono.

## 6. Sessao e passphrase

- `ThpCreateNewSession` numa sessao nova (1 a 255); a 0 e a sem carteira (`docs/common/thp/sessions.md:20-27`).
- O firmware da Escalibur recusa o campo `passphrase` do host, ate vazio (`core/src/apps/common/passphrase.py:13, 23-37`).
  Com a protecao ligada ou `on_device`, o aparelho mostra o teclado (ButtonRequest 19). O Kit nunca escreve o campo 1
  (teste `semPassphrase`).
- So as mensagens de `mensagens.lock` respondem (`core/src/apps/workflow_handlers.py:255-336`); o teste
  `mensagensDoLock` confere a lista do Kit contra o arquivo.
- Cardano (proximo lote): mandar sempre `derivation_type = ICARUS` (`common/protob/messages-cardano.proto:12`).

## 7. Transporte fisico

> **24/11/2026: so NFC.** O dono decidiu: a Escalibur Cold fala com o iPhone so por aproximacao (NFC), sem cabo e sem
> Bluetooth, e o app nunca pede permissao de Bluetooth. O formato do fio e o de `escalibur-cold/NFC-FORMATO.md` (v1):
> AID `F0455343434F4C4401`, SELECT, EXCHANGE `80 E0 00 00 Lc <pacote THP> 00` com os zeros do fim cortados, meio-duplex
> por consulta, pacote THP de 244 B. No Kit: `Transport/ColdAPDU.swift` (enquadramento puro, testado com os vetores da
> secao 9 do formato), `Transport/ColdTapTransport.swift` (o THP por toques: sem toque, mandar espera o proximo e
> receber espera ate o prazo), `Tap/ColdTapFlow.swift` (o pedido por toques: pareamento em 3, leitura das chaves em 1) e
> `Tap/ColdTapLog.swift` (o registro de toques, 90 dias, so no aparelho). No app: `Services/Cold/NFCTapReader.swift`, o
> unico arquivo com Core NFC. A ponte UDP do emulador (`porta + 7`) e `Tests/EscaliburColdTests/ColdNFCEmulatorTests.swift`.
> O texto abaixo sobre Bluetooth e USB fica como registro da base; a secao 9 esta OBSOLETA.


**Bluetooth LE** (`nordic/trezor/trezor-ble`):
- Servico `8c000001-a59b-4d58-a9ad-073df69fa1b1`; RX (o host escreve, com e sem resposta) `8c000002-...`; TX
  (notificacao, os pacotes THP) `8c000003-...`; uma segunda notificacao `8c000004-...` (estado)
  (`src/ble/ble_internal.h:35-48`, `src/ble/service.c:58-72`). Mesmos UUIDs no trezorlib (`python/src/trezorlib/transport/ble.py:48-50`).
- Pacote THP de 244 bytes (spec:132-134; `core/embed/io/ble/inc/io/ble.h:33-34`); MTU L2CAP 247 (`prj.conf:80`),
  buffer ACL 251 (`prj.conf:77`).
- Todas as caracteristicas exigem enlace cifrado (`BT_GATT_PERM_*_ENCRYPT`, `service.c:60-71`); SMP so Secure
  Connections, MITM obrigatorio, bonding obrigatorio, privacidade LE, ate 8 pareados, 1 conexao (`prj.conf:35-47`).
  O aparelho so anuncia para parear pela tela "parear novo aparelho" e mostra o codigo de 6 digitos do Bluetooth para
  comparar (`core/src/apps/management/ble/pair_new_device.py:35-62`).
- O trezorlib no macOS escreve com resposta (`ble.py:57`); o Kit deve fazer o mesmo no iPhone.

**USB**: interface WebUSB (classe de fabricante), endpoints de 64 bytes, VID 0x1209 PID 0x53C1
(`core/embed/io/usb/usb_config.c:65-72, 101-118`; `core/embed/io/usb/inc/io/usb.h:24`). No emulador, a mesma interface e
UDP na porta base (`usb_config.c:42-47`).

## 8. O que esta provado contra o emulador

`Kit/Tests/EscaliburColdTests/ColdEmulatorTests.swift` (pulado sem o emulador; os vetores do trezorlib e a camada 2
com perda e repeticao de pacotes ficam em `ColdVectorTests.swift` e `ColdLinkTests.swift`, sempre): canal, handshake, pareamento por codigo,
credencial, sessao sem passphrase do host, Features, endereco BTC m/84'/0'/0'/0/0 e EVM m/44'/60'/0'/0/0 sem e com
confirmacao na tela, xpub das contas, iguais aos do `EscaliburKeys` para a frase `all x12`; reconexao com substituicao
de canal (sem tela) e depois de desligar e ligar (com "Conectar?"); codigo errado recusado. Quem aperta a tela e
`tools/cold/emulador.py` (debuglink, porta + 1): le o codigo com `DebugLinkGetPairingInfo` e confirma como o DebugUI do
trezorlib. Ele sobe o emulador e o modelo do TROPIC01 em portas proprias (o `emu.py` fixa o modelo na 28992).

Nao provado: Bluetooth e USB reais, aparelho real, PIN, passphrase ligada, assinatura.

Desde 25/11/2026 o emulador de teste tem o PIN 1234 (o firmware so pareia com o PIN digitado na hora); o auxiliar digita o
PIN em todo teclado de PIN que aparecer. `ColdOrderEmulatorTests.swift` prova, pela conversa da base no UDP: as contas de
Solana, Tron, XRP Ledger, Stellar e Cardano (Icarus) iguais as da carteira quente; um envio de Bitcoin montado pelo
`UTXOPlanner` e um de EVM assinados no aparelho a partir so da tabela do pedido (`ColdOrderHost`), conferidos pelo app
(`ColdOrderCheck`) e iguais, byte a byte, a assinatura deterministica da chave da frase; e um pedido adulterado (valor
trocado na tabela) que o aparelho assina mas o app recusa antes de transmitir.

## 8.1 Pedido completo (assinar por toques)

O formato e o do `PEDIDO-FORMATO.md` do repositorio da Escalibur Cold (v1), no Kit em `Order/`:
- `ColdBitcoinOrder` e `ColdEVMOrder` montam a abertura e a tabela a partir da transacao do plano (`UTXOSignableTransaction`
  com as anteriores, `EVMTransaction`), com os mesmos bytes do trezorlib; `ColdOrderWire.package` faz o pacote (ESCP,
  chaves em ordem, SHA-256 = `pedido_id`) e le a resposta guardada (ESCR); os vetores da secao 9 do formato estao em
  `ColdOrderTests`.
- Toque 1: `EscaliburPedidoEntregar` em partes de 8000 B, na sessao 0 de um canal novo com a credencial
  (`ColdTapFlow.deliver`). A primeira parte (deslocamento 0, dados nao vazios) leva o campo 5 `chave_volta`: a chave
  publica X25519 (32 B) de um par novo por pedido, que so existe na memoria do `ColdSignModel`. Nao ha toque 2: a resposta
  volta pelos QR cifrados que o aparelho mostra (8.2). 20002 e 20003 estao reservados.
- A conferencia antes de transmitir: so as assinaturas do aparelho sao usadas, verificadas contra o digesto que o app
  calcula e a chave guardada da conta; no Bitcoin a transacao serializada pelo aparelho tem de ser igual a do app.
- Falta: o emulador com o pedido e a volta por QR para o teste ponta a ponta pelo formato
  (`ColdOrderFormatEmulatorTests`, ESCALIBUR_COLD_PEDIDO=1) e a ponte NFC (ESCALIBUR_COLD_PONTE_NFC=1). Os dois leem os
  quadros pelo comando `qr-volta` do `tools/cold/emulador.py`, que ainda nao existe: ele tem de ler do trace da debuglink o
  texto de cada quadro da tela "Signed" (ou "Nothing was signed") e responder `OK <quadro 0>|<quadro 1>|...`.

## 8.2 Volta da assinatura por QR cifrado (QR-VOLTA-PROJETO do repositorio da Escalibur Cold)

No Kit em `Order/ColdQRReturn.swift` (o app abre), e o lado do aparelho para os testes em
`Kit/Tests/EscaliburColdTests/GeradorQuadrosQR.swift` (cifra e fatia como o firmware fara).
- Cifra: HPKE (RFC 9180) modo base, `.Curve25519_SHA256_ChachaPoly`, uma vez so, seq 0. `info` = "Escalibur Cold QR v1"
  || `pedido_id`; `aad` = os 12 bytes comuns do quadro (0xEC, tid, N, L). Bloco = `enc` (32) || cifrado || tag (16):
  L = ESCR + 48, de 120 a 8240.
- Quadro antes do base45 (RFC 9285): 0xEC, tid (8) = SHA-256("Escalibur Cold QR tid v1" || chave_volta)[0..8], i, N
  (3 a 45), L (2, big-endian), e `blob[i*c : min(L, (i+1)*c)]` com c = ceil(L/N). Faixas do C.3: versao 5 (68 B uteis, ate
  6 quadros), 7 (105, ate 24), 10 (194, ate 45).
- O app: ignora o que nao decodifica, nao comeca com 0xEC, tem N diferente do da regra da C.3 para aquele L, ou nao tem
  o comprimento exato que (i, N, L) dao (nada e completado com espacos, nem no fim nem no comeco); outro tid conta como
  "outro pedido". Os quadros do tid ficam separados por (N, L), no maximo 4 conjuntos (o que esta ha mais tempo sem quadro
  novo sai); repeticao nao muda nada; mesmo indice com bytes diferentes fica o mais novo. O primeiro conjunto que completar
  e aberto; se nao abrir, so ele sai, e isso e uma falha da B.5: a primeira segue em silencio, a segunda para. O motivo no
  registro de toques e "conflito" se houve mais de um (N, L) na leitura, senao "aead". O "X de N" e o do conjunto mais
  adiantado. Depois de abrir: `ColdOrderWire.parseResult` e `ColdOrderCheck`, como antes. (Decisoes de 26/11/2026, que
  valem para o app, o firmware e a referencia em Python.)
- Nenhum quadro comeca com espaco: o app sorteia outro par enquanto `tid[0]` estiver em {10, 55, 100, 145, 190, 235} (o
  primeiro caractere seria espaco, 0xEC00 + b = 36 mod 45). O ultimo caractere de base45 nunca e espaco (a trinca vai ate
  32 no terceiro digito, o par ate 5 no segundo).

### Vetores (formato do arquivo)

`tools/cold/vetores-qr/app.json` e gerado pelo app (`ESCALIBUR_COLD_QR_GRAVAR=1 swift test --filter vetoresDoApp`, e o
teste confere que o arquivo e o que o gerador da). O firmware grava `firmware.json` no mesmo formato, e o teste
`vetoresDoFirmware` o le de `tools/cold/vetores-qr/firmware.json` (copia no repositorio), de
`~/projects/escalibur-cold/builds/palavras6/vetores-qr/firmware.json` ou de `ESCALIBUR_COLD_QR_VETOR`. JSON:

    { "formato": "<texto livre>",
      "casos": [ { "nome": "evm_assinado",
                   "skR": hex32, "pkR": hex32,        chave de TESTE do app (o app precisa de skR para abrir)
                   "skE": hex32 (opcional), "pkE": hex32,   efemera do aparelho; com skE o app refaz e compara byte a byte
                   "pedido_id": hex32, "escr": hex,    a resposta guardada em claro (ESCR)
                   "info": hex, "tid": hex8, "aad": hex12,
                   "L": int, "N": int, "versao": int, "modulo": int, "c": int,
                   "blob": hex,                        enc || cifrado || tag
                   "quadros": ["<texto base45 do quadro 0>", ...] } ] }

Hex em minusculas, sem prefixo. O app confere em cada caso: pkR de skR, tid, info, L = |escr| + 48 = |blob|, N quadros,
os quadros montados (de tras para frente) abrem com skR e dao o ESCR, o bloco abre com info e aad; com skE, o gerador do
app da o mesmo pkE, o mesmo bloco, os mesmos quadros, a mesma versao, modulo e c. Os casos do app: `evm_assinado` (5/3),
`recusa` (5/3), `bitcoin_grande` (7/20) e `teto` (L = 8240, 10/43). Para o vetor do firmware, use o skR e o pkR de um caso
do app.json (ou outro par de teste) e o skE fixo da funcao privada dos testes do firmware.

## 9. Plano do Bluetooth no app (OBSOLETO desde 24/11/2026: so NFC, ver secao 7)

**Codigo**: um `ColdTransport` em `App/EscaliburWallet/Services/Cold/` (o Kit nao abre radio):
`CBCentralManager` -> procura pelo servico `8c000001-...` -> conecta -> descobre RX e TX -> liga notificacao no TX ->
`send` escreve 244 bytes em RX com resposta (`.withResponse`); `receive` le de uma fila alimentada por
`didUpdateValueFor`. Conferir `maximumWriteValueLength(for: .withResponse) >= 244` antes de usar; se for menor (iOS
antigo sem extensao de dados), recusar com mensagem clara, porque o THP do aparelho nao aceita outro tamanho.

**Info.plist**: `NSBluetoothAlwaysUsageDescription` (obrigatoria desde o iOS 13; sem ela o app cai ao abrir o
CoreBluetooth). Nada de `UIBackgroundModes`/`bluetooth-central` neste momento: a conversa acontece com o app aberto e o
usuario olhando a carteira. Assinar com o app em segundo plano nao e caso de uso.

**App Store**: CoreBluetooth e framework do sistema e nao precisa de entitlement nem MFi (o MFi e para acessorio
Bluetooth classico ou Lightning/USB). A revisao pede o texto de uso e, na nota ao revisor, como testar sem o aparelho
(provavelmente um video). O "Nutrition label" de privacidade nao muda (nada sai do aparelho do usuario).

**Verificador**: a regra 1 proibe `import Network`, sockets, `CFStream`, `Input/OutputStream` no app, mas nao cita
CoreBluetooth. No Kit, a regra nova do EscaliburCold ja recusa `import CoreBluetooth` (o radio fica no app). No app,
`import CoreBluetooth` passaria hoje sem regra nenhuma, o que e fraco: propor uma regra que permita CoreBluetooth so
no arquivo do transporte frio, com os UUIDs travados. A regra de
entitlements (`tools/conferir-entitlements.py`) nao muda sem modo de fundo. Os `simbolos*.lock` sao do nucleo Android
e do C; conferir no primeiro build se a lista de simbolos do app pede entrada.

**Riscos**:
- Dois pareamentos: o do sistema (Bluetooth, codigo de 6 digitos comparado, faz o bond) e o do THP (codigo digitado no
  app, faz a credencial). O usuario ve dois codigos: a tela do app tem de explicar a ordem. O do sistema dispara
  sozinho no primeiro acesso a caracteristica cifrada; o app nao controla o dialogo.
- O iPhone guarda o bond; se o usuario apagar o aparelho ou "esquecer" no Ajustes, o outro lado fica com bond velho e
  a conexao falha ate refazer dos dois lados (o aparelho guarda ate 8).
- Privacidade LE: o endereco do aparelho muda; reconectar pelo identificador do `CBPeripheral` (que o iOS mantem para
  aparelhos com bond), nao pelo endereco.
- MTU: 244 depende de extensao de comprimento de dados; aparelhos e iOS sem ela quebram.
- Reconexao: canal THP vive no aparelho (substituicao de canal economiza a confirmacao); queda de Bluetooth no meio
  de uma mensagem pede canal novo.
- Uma conexao por vez no aparelho (`CONFIG_BT_MAX_CONN=1`): com o Suite ou outro app conectado, o iPhone nao entra.

**USB no iPhone**: iPhone com USB-C nao tem acesso de app a dispositivo USB de classe de fabricante (WebUSB) sem
programa MFi/acessorio externo (ExternalAccessory exige MFi; DriverKit e so iPad e Mac). Por isso Bluetooth primeiro.
