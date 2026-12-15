# Ordem limite na CoW e na 1inch

Pedido do dono em 29/11/2026: a ordem limite pode ir só para a CoW, só para a 1inch ou para as duas. Decisão do mesmo dia, depois do teste ao vivo: o dono faz muitas ordens do mesmo token, em preços e quantidades diferentes (uma escada), então a regra do saldo inteiro e a regra de "nenhuma outra ordem aberta" saíram. "Nas duas" são duas ordens gêmeas e independentes, uma na CoW e uma na 1inch (com a FeeTaker), com a mesma quantidade, o mesmo preço limite e o mesmo prazo. Se as duas executarem, o dono vende o dobro: "vamos ter que deixar rolar", com o aviso claro antes.

Decisão do dono em 07/12/2026: "Nas duas" é o livro padrão de toda ordem limite nova, e o app não cancela nada sozinho. Até essa data o dono assinava junto, no mesmo destravar, o cancelamento da CoW (`OrderCancellations` só com o UID da ordem), e o vigia o enviava à CoW quando a da 1inch executava. Saiu: a CoW chama esse cancelamento de melhor esforço (não garantia nada), ele exigia guardar uma assinatura no aparelho e num arquivo fora dos metadados cifrados, e o dono prefere decidir. Quando uma das duas executa, o app avisa, e a lista mostra a outra com "A outra ordem do par executou; esta ainda vale" e o cancelar como ação principal.

O livro que vale de fato é `LimitOrderVenue.effective`, a mesma regra no iOS e no Android, e é o que a tela marca: só a CoW na Escalibur Cold com firmware anterior a 2.13.1.6, na rede sem a 1inch (`OneInchProtocol.supports`), na compra da moeda nativa (`DualLimitRefusal.nativeBuyNotSupported`) e ao editar uma ordem só da CoW. A tela nunca marca "Nas duas" quando a ordem iria só para a CoW.

**Nesta versão a 1inch está ligada** (`OneInchProtocol.enabled` verdadeiro, no Kit, desde 07/12/2026), com a FeeTaker e as gêmeas sem predicado. A Escalibur Cold assina a 1inch (só nela e nas duas) a partir do firmware 2.13.1.6, pelo lote; com firmware anterior, ou sem a versão informada, segue só com a CoW (seção "A Escalibur Cold"). Se a 1inch for desligada de novo, o caminho de uma ordem já assinada segue (seção "O interruptor").

## O que a rede garante, e o que não garante

1. **Nada na rede amarra as duas.** O livro público da 1inch só aceita ordem com a FeeTaker e recusa qualquer predicado (teste ao vivo de 29/11/2026), então a da 1inch não morre quando a da CoW executa. Para uma conta comum (EOA) não há jeito na rede de a da CoW morrer quando a da 1inch executa: os ganchos da CoW são melhor esforço e o erro deles é engolido, ERC-1271 e ComposableCoW pedem conta de contrato, e `invalidateOrder`/`setPreSignature` pedem uma transação do dono.
2. **O app avisa, e o dono decide.** O vigia (`watchTwins` com a lista aberta, `DualLimitTwinWatch.live` na checagem de segundo plano) só lê a rede: nunca envia nem assina nada. Quando a faixa da 1inch mostra a ordem preenchida e a CoW ainda lista a dela aberta, sai o aviso "A ordem da 1inch executou" (a outra ainda vale e pode ser cancelada pelo app); quando a da CoW executa com a da 1inch aberta, o aviso de executada diz que a da 1inch ainda vale. Os avisos saem uma vez, com as guardas de sempre (iOS `LimitOrderWatch`, Android `VigiaDeOrdens`), e só nas carteiras sem passphrase. A carteira com passphrase (e, no iPhone, a atualização em segundo plano desligada) não tem aviso: só a lista mostra, e a revisão diz isso.
3. **A que sobra continua valendo até o prazo.** A lista marca a outra com "A outra ordem do par executou; esta ainda vale" e o cancelar como ação principal: a da CoW como qualquer ordem dela, a da 1inch só com o `cancelOrders` na rede (com gas), com o custo na revisão antes de assinar.
4. **Cada livro só tira o que pode.** Nenhum dos dois contratos vende mais que o saldo da carteira, nem mais que a autorização exata dada a ele (VaultRelayer da CoW, AggregationRouterV6 da 1inch). Nenhuma autorização é ilimitada.

O pior caso de uma ordem nas duas: as duas executam inteiras, e saem `2 × quantidade` do token, cada metade ao preço limite ou melhor. A revisão diz isso em palavras simples e pede o aceite (`PlanReview.acknowledgement`, a caixa de aceite do app): "A ordem vai para a CoW e para a 1inch, como duas ordens separadas. As duas podem executar: nesse caso você vende o dobro desta quantidade ao preço limite ou melhor. Quando uma executar, o app avisa e você decide se cancela a outra."

## Autorizações com uma escada

Cada livro tem a própria autorização, sempre exata, nunca ilimitada, recalculada a cada ordem nova:

- **CoW:** `allowance(dono, VaultRelayer)` = soma do que falta vender das ordens abertas na CoW nesse token (pela API da CoW, a mesma conta de antes da 1inch) + a ordem nova. A soma tem de caber no saldo. Se a autorização atual for maior, o plano a reduz para a soma. É o comportamento de sempre da CoW (14/10/2026), agora também no lado da CoW da ordem nas duas.
- **1inch:** `allowance(dono, AggregationRouterV6)` = soma das ordens abertas na 1inch nesse token (as que a API lista e a faixa do invalidador diz abertas na rede, cada uma pelo valor inteiro, porque é inteira) + a ordem nova. A soma tem de caber no saldo. Vale igual para a ordem só da 1inch e para a gêmea.
- **As duas juntas:** cada livro, sozinho, fica dentro do saldo; somados, podem passar dele (até o dobro das ordens nas duas). É isso que deixa as duas executarem, e o saldo é o teto real.
- A autorização cai a cada execução (o `transferFrom` a consome), então depois de execuções ela fica na soma do que ainda vale, e a próxima ordem a acerta de novo.

As outras conferências ficam: a lista de tokens e as regras de risco, o destinatário igual ao dono (CoW `receiver` e o recebedor final dentro da FeeTaker), os tetos da taxa da 1inch, os nonces em sequência, o saldo nativo para o gas.

## Quando uma execução dupla consome o que outro degrau precisava

Exemplo: saldo 100, escada nas duas com degraus de 30 (preço A), 30 (preço B) e 40 (preço C). CoW autorizada em 100, 1inch em 100.

- **Nenhum livro vende mais que o saldo nem mais que a autorização dele.** A da 1inch tira o token com `transferFrom` dentro de `OrderMixin._fill`; sem saldo ou sem autorização, a transferência falha e o preenchimento inteiro reverte (`TransferFromMakerToTakerFailed`), inclusive a marca no invalidador, que é gravada na mesma transação. A da CoW tira pelo `vaultRelayer.transferFromAccounts` dentro de `settle`; sem saldo, a liquidação reverte.
- **A ordem sem saldo simplesmente não executa e continua assinada até vencer.** A da 1inch é inteira, de uma vez (`PartialFillNotAllowed` se o valor não for o da ordem): com saldo menor que ela, não sai nada. A da CoW pode sair em partes (a ordem nas duas é `partiallyFillable`): com algum saldo, sai até onde der. Se o saldo voltar (um recebimento, outra ordem que compra o token), elas voltam a poder executar, até o prazo. A lista mostra "Sem saldo para executar agora. Volta a valer se o saldo voltar, até vencer." na da 1inch quando saldo ou autorização não cobrem o valor inteiro, e na da CoW quando não sobra nada; a leitura é pelo maior de duas fontes, então o aviso só aparece quando as duas concordam.
- **Quem fica sem saldo é quem for atingido depois, não quem tem o pior preço.** As execuções acontecem na ordem em que o mercado chega a cada preço e em que um executor as pega; o contrato não olha as outras ordens. Se o preço A bater e as duas gêmeas de A executarem (60 saem), sobram 40: as de B (30) ainda cabem uma vez; a primeira de B que executar leva 30 e sobram 10. Daí em diante, as da 1inch que restam (a outra de B, a de C) não executam, porque são inteiras; as da CoW (a outra de B, a de C) ainda podem sair em parte, até os 10, na ordem em que forem atingidas.
- **O pior caso total:** o que sai nunca passa do saldo, e nunca passa de `min(saldo, autorização da CoW + autorização da 1inch)`. Com a escada inteira nas duas, até o dobro da escada pode ser vendido se houver saldo para isso (por exemplo, se mais do token chegar antes dos degraus de cima).

O que foi conferido no código:

| Afirmação | Onde |
| --- | --- |
| A da 1inch exige o valor inteiro quando não aceita parcial | `OrderMixin.sol` `_fill`: `if (!order.makerTraits.allowPartialFills() && makingAmount != order.makingAmount) revert PartialFillNotAllowed();` |
| A marca no invalidador e a transferência ficam na mesma transação, e a falha de transferência reverte tudo | `OrderMixin.sol` `_fill`: `checkAndInvalidate` antes de `_callTransferFromWithSuffix(...)`, que faz `revert TransferFromMakerToTakerFailed()` |
| A da 1inch vale até o prazo | `OrderMixin.sol` `_fill`: `if (order.makerTraits.isExpired()) revert OrderExpired();` |
| Cancelar na 1inch liga os bits da faixa (o dono, com gas) | `OrderMixin.sol` `cancelOrder` → `massInvalidate`; `cancelOrders` em lote |
| O predicado, se houvesse, seria conferido antes do preenchimento | `OrderMixin.sol` `_fill`: `if (!checkPredicate(predicate)) revert PredicateIsNotTrue();` (a Escalibur não grava predicado; a leitura recusa extensão com ele) |
| A da CoW vale até o prazo, sai em partes se parcial, e nunca passa da quantidade | GPv2Settlement `computeTradeExecution`: `require(order.validTo >= block.timestamp, "GPv2: order expired")`, o ramo `partiallyFillable`, `require(currentFilledAmount <= order.sellAmount, "GPv2: order filled")` (código público do contrato, lido em 29/11/2026) |
| Cancelar a CoW na rede grava o máximo em `filledAmount` | GPv2Settlement `invalidateOrder`: `filledAmount[orderUid] = type(uint256).max` (idem) |
| A CoW tira o token pelo VaultRelayer dentro de `settle` | GPv2Settlement `settle`: `vaultRelayer.transferFromAccounts(inTransfers)` (idem) |

Não verificado aqui: o código do `GPv2VaultRelayer.transferFromAccounts` (que a falta de saldo reverte a liquidação inteira vem da documentação da CoW e do uso de `transferFrom` do ERC-20, não de leitura do arquivo); que o livro da CoW mantém a ordem sem saldo como "sem saldo" e volta a oferecê-la aos solvers quando o saldo volta (comportamento do serviço da CoW, documentado por ela, não do contrato); que a API da CoW aceita o `OrderCancellations` enviado depois, sem a ordem estar aberta no aparelho (é o mesmo pedido que o "Cancelar" de hoje envia; o formato bate com o vetor independente em `DualLimitOrderTests.cancellationVector`).

## Riscos que sobram

| Risco | Quando | O que o app faz | O que fica |
| --- | --- | --- | --- |
| As duas executam (vender o dobro) | O mercado bate o preço nos dois livros, ou uma executa e o dono não cancela a outra | Revisão com o aceite; o aviso quando uma executa; a outra na lista com "A outra ordem do par executou; esta ainda vale" e o cancelar como ação principal; as duas executadas aparecem marcadas como gêmeas | Aceito pelo dono. O aviso depende da checagem de segundo plano rodar |
| A outra fica valendo | Uma executou e o dono não cancelou a outra | A nota e o botão na lista; na da 1inch, o custo na revisão | Precisa da ação do dono (e de gas, na da 1inch) |
| Degrau sem saldo | Uma execução dupla, ou outra saída, levou o saldo | "Sem saldo para executar agora" na lista | A ordem continua assinada e volta a valer se o saldo voltar, até vencer |
| A 1inch não responde (fora do ar, 429 com a chave pública) | A cota da conta gasta por qualquer um, ou a API fora | A linha da 1inch sai do registro local (`OneInchOrderRecord`) e da faixa lida na rede; o cancelamento na rede sai do registro, ou da gêmea pelos traits refeitos; a lista diz "A 1inch não respondeu: ordens da 1inch assinadas fora deste aparelho podem faltar nesta lista." | A ordem assinada em outro aparelho, ou antes desta versão sem gêmea, só aparece quando a 1inch voltar |
| Registro perdido (app apagado, outro aparelho) | Reinstalar sem o metadado | A lista da 1inch (na conta que já usou a 1inch nesta rede) mostra a ordem quando a API responde; a da CoW aparece sempre | Sem aviso nem registro local para aquela ordem; o dono cancela à mão. Sem a marca da 1inch na carteira reinstalada, a lista não pergunta à 1inch (falta um "buscar ordens desta carteira na 1inch") |
| O cancelamento da 1inch e a execução na mesma janela | Quem vê o `cancelOrders` na fila pública executa antes | Na Ethereum o cancelamento vai pela rota privada, como a troca. A faixa é lida antes de montar o cancelamento (bit 0 ligado: nada é montado) e a base é gravada (seção "A prova do cancelamento da 1inch"); a palavra 3, ou outra palavra fechada, sozinha nunca libera a renovação nem separa as gêmeas; executada antes, a gêmea conta como executada (a lista diz que a da CoW ainda vale) | Sem a prova (a rede não respondeu, ou o bloco ainda não é definitivo), a renovação espera e a da CoW fica ligada à gêmea, sem Editar nem Renovar. Encerrada fora do app, sem prova possível: a renovação recusa e a lista pede o cancelar |
| A ordem antiga da CoW executa na janela do Editar ou do Renovar | Um solver liquida a antiga entre a tela e o `invalidateOrder` (que grava o máximo em `filledAmount` sem olhar o que havia) | A prova do cancelamento da CoW antes de montar a nova (seção "A prova do cancelamento da CoW"); no par, a da CoW é cancelada logo depois de a da 1inch confirmar, sem esperar a prova da 1inch | Executou, ou sem prova: a nova não é montada, e o dono cria de novo à mão. O Editar passa a esperar o bloco do cancelamento ficar definitivo (minutos) |
| A autorização que sobra | A ordem venceu, foi cancelada ou executou em parte: a autorização exata dada ao VaultRelayer da CoW e ao AggregationRouterV6 da 1inch continua no contrato do token | Nenhuma autorização é ilimitada: ela fica na soma das ordens que existiam, e a próxima ordem do token a acerta de novo (para baixo, se for o caso). Sem ordem assinada viva, nenhum dos dois contratos tira nada sozinho: os dois só movem o token para liquidar uma ordem assinada pelo dono | A autorização parada vale até outra ordem do token acertá-la, ou até o dono revogá-la. Igual nos dois livros: o risco que sobra é o do contrato de cada livro (um defeito nele alcançaria até esse valor) |
| Fria | O firmware do aparelho é anterior a 2.13.1.6 (ou a versão não foi informada) | O livro fica só na CoW (`LimitOrderVenue.effective`), e o formulário diz por quê numa linha | Ver "A Escalibur Cold" |

## Numeração da 1inch

A ordem sem preenchimento parcial usa o invalidador por bits do contrato: o mesmo bit liga quando ela é preenchida e quando é cancelada. Para a rede provar o que aconteceu, cada ordem da Escalibur usa uma faixa sorteada só dela (`nonce = faixa << 8`, bit 0). O cancelamento deste app sempre liga os bits 0 e 1, numa transação `cancelOrders`. Palavra 1: preenchida, ou cancelada por um `cancelOrder(makerTraits, hash)` avulso (pelo site da 1inch, com a mesma frase), que liga só o bit 0 e não emite `OrderFilled`: a palavra 1 sozinha não prova execução (seção "A palavra 1 não prova execução"). Palavra 3: cancelada pelo dono, ou preenchida e cancelada depois (o `massInvalidate` não reverte com o bit já ligado): só a prova do bloco do cancelamento separa as duas (seção "Riscos que sobram"). Outra com o bit 0: encerrada por fora da Escalibur. A faixa fica no registro da ordem (`OneInchOrderRecord`), no das gêmeas e no de "Refazer quando vencer", e o sorteio nunca devolve a faixa de uma ordem que o app conhece.

A leitura é `bitInvalidatorForOrder(dono, nonce)`: o contrato lê a palavra `nonce >> 8` (`BitInvalidatorLib.checkSlot`), então vai o nonce da ordem (`faixa << 8`). Até 07/12/2026 o app mandava a própria faixa e lia a palavra `faixa >> 8`, que não é a da ordem: toda ordem parecia aberta.

## A prova do cancelamento da 1inch

Revisão de 07/12/2026. A palavra 3 é a de uma ordem cancelada e a de uma executada e cancelada depois. O app separa as duas sem estado histórico:

1. Ao montar o cancelamento, a base: um bloco um pouco atrás do último das duas fontes, com o mesmo hash nas duas, em que a faixa de cada ordem tem o bit 0 desligado nas duas (`eth_call` fixado pelo hash do bloco, EIP-1898). Com o bit 0 ligado nas duas, nada é montado.
2. Depois do envio, a transação e a base vão ao registro das gêmeas e ao da ordem da 1inch, e a uma cópia na memória do processo (`OneInchCancelMemory`), para a gravação recusada não perder a prova. A gravação recusada vira nota na tela.
3. A prova: o recibo nas duas fontes, com o mesmo bloco N e o mesmo hash, sucesso, do dono para o contrato da 1inch; N definitivo nas duas (`safe` ou `finalized` da rede, senão o último bloco menos uma folga por rede: 64 na Ethereum, 4.800 na Arbitrum, 600 na Base, 256 na Polygon, 60 na BNB, 12 na Avalanche, 300 na Linea); o hash de N e o da base ainda os mesmos nas duas; e nenhum `OrderFilled` da ordem de B0 + 1 até N (`eth_getLogs` em faixas de até 1.000 blocos, divididas se o RPC recusar, até 100.000 blocos; N pelo hash). Com N ainda não definitivo, nada é decidido: a renovação espera com "Esperando o cancelamento da 1inch ficar definitivo na rede".
4. A prova lida uma vez fica gravada (`oneInchCancelProved`, `cancelProved`): com a faixa fechada, não é lida de novo.

Até a prova, a da CoW continua ligada à gêmea ("Gêmea na 1inch cancelada; conferindo se executou antes"), sem Editar nem Renovar. Encerrada fora do app (outra palavra ímpar, ou a palavra 3 sem o cancelamento guardado), a prova não existe: a renovação recusa, e a lista diz para cancelar a da CoW se o dono não quiser vender o dobro. A ordem só da 1inch renovada passa pela mesma conferência. O registro da ordem da 1inch com o cancelamento ainda sem prova não sai com a faixa fechada: fica até a prova ou o prazo.

A base é opcional (pentest final de 07/12/2026). Se não der para lê-la (a rede sem resposta, fontes discordando), o cancelamento é montado do mesmo jeito, sem a base, e a revisão diz: "Sem a conferência de que a ordem não executou antes. Depois deste cancelamento, renovar fica indisponível para ela." A leitura da faixa que não veio também não segura o plano. Só as duas fontes com o bit 0 ligado dizem "já encerrada" e nada montam. Renovar e Editar ficam barrados sem a prova; cancelar, nunca.

## A prova do cancelamento da CoW

Pentest final de 07/12/2026. O `GPv2Settlement.invalidateOrder` grava `filledAmount[uid] = max` sem olhar se a ordem já tinha sido preenchida: depois dele a rede não diz mais se ela executou, nem quanto. O Editar e o Renovar montam a ordem nova com o valor que a tela mostrava; se a antiga executasse entre a tela e o cancelamento, o dono vendia a antiga e a nova, sem aviso. A nova só é montada com a prova, a mesma máquina da 1inch (`OneInchCancelProver`: duas fontes, faixas de logs, bloco definitivo):

1. A base B0, ao montar o cancelamento (`planCancel`): `filledAmount(uid)` num bloco fixado pelo hash (EIP-1898), igual nas duas fontes (`CoWCancelBase`). Sem ela, o cancelamento sai do mesmo jeito, com a nota na revisão ("Sem a conferência de que a ordem não executou antes. Depois deste cancelamento, a ordem nova não é montada na mesma tela: crie de novo, se quiser.").
2. Depois de o `invalidateOrder` confirmar: o `filledAmount` de agora no máximo, nas duas fontes; a base não mostra mais vendido do que a lista mostrava quando o dono abriu a edição (`replacingShownSold`); o recibo nas duas fontes (sucesso, do dono para o GPv2Settlement, com o `OrderInvalidated` deste UID), num bloco N definitivo; e nenhum evento `Trade` com este UID de B0 + 1 até N. O evento é `Trade(address indexed owner, address sellToken, address buyToken, uint256 sellAmount, uint256 buyAmount, uint256 feeAmount, bytes orderUid)`: só o dono é indexado, então o filtro é pelo dono e o UID é comparado nos dados. Um `Trade` depois do `invalidateOrder` no mesmo bloco reverte: qualquer `Trade` do UID em N veio antes dele.
3. A conferência cruzada com a API da CoW: o `executedSellAmount` dela também não passa do que a lista mostrava.

Executou, inteira ou em parte: a etapa 2 recusa com "A ordem antiga executou antes do cancelamento. Confira o saldo e crie a ordem de novo, se quiser.", e o app não propõe valor sozinho. Sem prova possível (sem a base, fontes mudas ou discordando, a API da CoW sem resposta): recusa também, e o dono cria a ordem nova à mão. O cancelamento em si nunca é bloqueado. A tela espera o bloco N ficar definitivo ("Esperando o cancelamento da ordem antiga ficar definitivo na rede"), como na 1inch: o Editar de uma ordem só da CoW deixou de ser imediato.

O endereço do GPv2Settlement é o mesmo em todas as redes (`CoWProtocol.settlement`), e os dois tópicos (`Trade` e `OrderInvalidated`) são conferidos contra o keccak256 das assinaturas nos testes; o formato do `Trade` foi lido na Ethereum em 07/12/2026.

No par, a ordem dos passos mudou para encolher a janela: depois de o cancelamento da 1inch confirmar, a da CoW é cancelada em seguida (antes ela ficava viva de 13 a 40 minutos, à espera do bloco definitivo da 1inch), e as duas provas rodam depois dos dois cancelamentos, antes da ordem nova. A 1inch ainda aberta, executada ou encerrada sem prova possível continua parando tudo antes de a da CoW ser cancelada. O cancelamento da CoW pela API (fora da rede) não foi somado: é melhor esforço, pede outra assinatura e a prova já cobre a janela.

O registro das gêmeas não chama de "sem executar" o que só viu o máximo: a da CoW cancelada na rede sem a prova deixa a da 1inch ligada ao par, com a nota ("Gêmea na CoW cancelada; conferindo se executou antes." ou, sem um cancelamento deste app guardado, "A gêmea na CoW foi cancelada na rede, e não dá para saber se executou antes."). Com a transação e a base guardadas no registro (`cowCancelTx`, `cowCancelBase`), o vigia da lista lê a mesma prova: um `Trade` antes do cancelamento conta a da CoW como executada (`cowFilledBeforeCancel`); nenhum, a da 1inch volta a ser uma ordem simples (`cowCancelProved`).

## A palavra 1 não prova execução

Pentest final de 07/12/2026. O app só afirma "executou" de uma ordem da 1inch com um `OrderFilled` do hash dela achado nas duas fontes (`TradeStateReader.oneInchFilled`, a mesma busca de logs da prova do cancelamento). A lista aberta guarda na memória do processo o último bloco em que viu cada ordem aberta (`OneInchFillMemory`; o bit só liga, então aberta numa leitura feita depois do bloco B quer dizer aberta em B) e, quando a faixa fecha só com o bit 0, lê os logs dali até o último bloco (10.000 blocos por passada; sem ponto de partida, os últimos 5.000). Achado: executada. Não achado, ou sem resposta: "encerrada na rede (executada, ou cancelada fora deste app)", na lista ("A gêmea na 1inch foi encerrada na rede: executou, ou foi cancelada fora deste app. Esta ainda vale. Se não quiser vender o dobro, cancele esta."), e nada de "você vendeu o dobro" sem prova.

A checagem de segundo plano não guarda o hash da ordem da 1inch (a cópia mínima fica fora dos metadados cifrados) e não tem como procurar o `OrderFilled`: o aviso dela é "A ordem da 1inch foi encerrada na rede", com "Ela executou, ou foi cancelada fora deste app. A outra ordem do par, na CoW, ainda vale." A lista prova quando o app abre. Para o "Refazer quando vencer" vale o lado seguro: a palavra 1 sem prova é "não refaz".

A ordem só da 1inch que sai da lista ganha a linha "Executada" e o aviso só com o `OrderFilled` achado (`TradeEngine.oneInchProgress`); antes ela sumia sem linha, porque o andamento só aceitava o UID da CoW.

## Refazer quando vencer

O que sobra para refazer é decidido pela rede (`TradeEngine.renewalLeft`), e o lado seguro de quem vai refazer é "não refaz", o contrário do lado seguro da lista (pentest final de 07/12/2026):

- **O prazo é pela hora da rede** (o menor tempo do último bloco de duas fontes, com um minuto de folga), nunca pelo relógio do aparelho: adiantado, ele refazia uma ordem ainda viva, e as duas executavam. O relógio do aparelho só escolhe quais registros vale a pena ler. Sem a hora da rede, a pergunta não sai.
- **A faixa da 1inch é lida estrita**: as duas fontes iguais. Fontes discordando são "não sei", nunca "aberta" (na lista e no cancelamento, a dúvida continua valendo "aberta").
- **A da CoW cruza a API com a rede**: o `filledAmount(uid)`, igual nas duas fontes. No máximo (cancelada na rede, e o máximo apaga o que foi preenchido), nada a refazer. Maior que o `executedSellAmount` da API, sem pergunta agora.
- **A ordem nas duas cuja parte da 1inch foi recusada ou ficou sem resposta certa** continua registrada como nas duas, com o hash e a faixa da 1inch tirados do plano: ela foi assinada e vale no contrato até o prazo, fora do livro. Como "só da CoW", o refazer não leria a faixa dela.

O vigia de segundo plano também não aposenta a cópia de uma gêmea pelo relógio do aparelho: só a leitura da rede (a hora da rede passada do prazo, a da 1inch fechada, a da CoW cancelada), ou um teto largo de 30 dias depois do prazo, para o arquivo não crescer sem fim.

O registro que a rede nunca consegue responder (a API da CoW que não devolve mais a ordem, o registro sem a faixa da 1inch) saía "não sei" para sempre e era consultado a cada abertura. Agora ele é aposentado 30 dias depois do prazo, pela hora da rede (`LimitRenewal.retirement`), sem pergunta: nada é refeito. O registro que a rede responde nunca é aposentado pelo tempo.

Ligar ou desligar o "Refazer quando vencer" de uma ordem aberta (10/12/2026) não cancela nem assina nada, em qualquer livro (`LimitRenewOnlyEdit`): o interruptor não faz parte da ordem assinada. Na só da 1inch e nas gêmeas, o "Editar a ordem" abre a mesma tela, e só o interruptor se grava ("Salvar"); valor, preço e prazo pedem cancelar e criar de novo. O registro é campo por campo o que o envio grava com o interruptor ligado: só na 1inch, o hash, o livro, a faixa e a expiração do registro local da ordem (`OneInchOrderRecord`); nas duas, o UID da CoW, o livro, o hash e a faixa da gêmea e o `validTo` da CoW. Nas gêmeas, as duas têm de estar abertas sem execução (`bothOpen` na lista e no registro das gêmeas, sem cancelamento enviado), ligadas uma à outra, com os mesmos termos e prazo, da mesma carteira e conta; qualquer outro estado (uma executou, "conferindo se executou antes", encerrada por fora) não mostra o Editar e não grava nada.

## Os livros de um par

Antes de montar qualquer ordem limite, e antes de qualquer assinatura, o motor pergunta o que os livros dizem do par (`TradeEngine.limitOrderSupport`, pedido do dono em 08/12/2026: a ordem de compra do KISHU só falhava depois de ele assinar e pagar as autorizações):

- **A CoW** responde por uma cotação pública com endereço sorteado. A recusa do token (`UnsupportedToken`, `UnsupportedBuyTokenDestination`, `UnsupportedSellTokenSource`, `TransferSimulationFailed`) vem antes de qualquer conta de preço, até com 1 wei. Qualquer outra resposta quer dizer que o token passa. Sem resposta, nada é bloqueado.
- **Só quando a CoW recusa**, a sonda da taxa na transferência (`TransferFeeProbe`): o par do token com a moeda embrulhada manda uma fração pequena a um endereço sorteado; ele manda metade à FeeTaker; a FeeTaker manda um quarto adiante. O que chegou em cada salto é lido pelo `balanceOf`, em duas fontes que têm de concordar. Perda de 0,1% ou mais num salto comum: o token cobra taxa na transferência. Nada é enviado, e nenhum endereço do dono entra.
- **O resultado** (`LimitOrderPairSupport`): comprado com taxa, nenhum livro ("Este token cobra taxa em cada transferência. A CoW e a 1inch não executam ordem limite de compra dele. Para comprar, use a troca imediata."); vendido com taxa, só a 1inch, com o aviso de que pode demorar ou não executar (o tomador recebe menos do que a ordem diz, e só preenche se o preço cobrir a taxa); a CoW recusa por outro motivo, ou a sonda não respondeu, só a 1inch ("A CoW não negocia este token. A ordem pode ir só pela 1inch."). Onde a 1inch não entra (a Escalibur Cold com firmware anterior a 2.13.1.6, a rede sem ela, a compra da moeda nativa, a edição), não sobra livro, e o texto manda para a troca imediata.

A tela faz a mesma pergunta ao escolher o par no modo Limite, mostra o motivo e tira o livro das opções; o livro efetivo deixa de ser "Nas duas" e "Só CoW" para esse par. O motor recusa de novo ao montar, por baixo. Cancelar nunca passa por essa conferência. A resposta fica guardada por 5 minutos; a consulta sem resposta não é guardada. Na rede com a 1inch e sem a CoW não há consulta, e a ordem só na 1inch segue como antes.

## A ordem assinada que a CoW recusou

A ordem que a CoW disse ter recusado, ou cuja criação ficou sem resposta certa, já foi assinada e vale no contrato até o `validTo`. O app a guarda (`SignedOrderRecord`), mostra na lista com `sources == 0` e só oferece o cancelamento na cadeia. Ela sai quando a hora da rede passa do prazo (um minuto de folga) ou quando a rede diz que terminou. Nunca fica para sempre: a ordem "até cancelar" é assinada com 364 dias.

Ela contava no "preso em ordens" (o livre da troca, da ponte e do envio), porque uma API maliciosa poderia guardar a ordem e responder "recusei". Desde 08/12/2026 há uma exceção (`TradeEngine.bookRefusesForGood`, `SignedOrders.locked`): a guardada **recusada de vez** não conta. É recusada de vez só com três leituras públicas dizendo sim: a CoW recusa o token do par agora (cotação pública, endereço sorteado) e o livro não tem a ordem em duas consultas espaçadas (`GET /orders/{uid}` com 404). Qualquer dúvida (sem resposta, o livro tem a ordem, a CoW negocia o token) e ela continua contando. Ela continua na lista, com a etiqueta "Recusada pela CoW", a frase do que fazer e a data em que sai, e com o cancelamento na cadeia.

Risco que sobra, e por que o cancelamento continua oferecido: a assinatura vale até o prazo. Quem tem a ordem assinada é só a CoW e o aparelho. Se a CoW passasse a aceitar o token, ela poderia registrar a ordem, que executaria pelo preço que o dono assinou, se o saldo e a autorização ainda estivessem lá. O `invalidateOrder` na cadeia acaba com isso de vez.

A soma que o `CoWPlanner` usa para a autorização vem só da lista da CoW, e a guardada não entra nela. A autorização exata dada ao VaultRelayer para a ordem recusada fica: o cancelamento na cadeia não a reduz (a revisão do cancelamento só leva o `invalidateOrder`). Sem ordem válida assinada, o VaultRelayer não puxa nada com ela, e a próxima ordem da CoW no mesmo token ajusta a autorização para a soma exata. Reduzir na mesma revisão ficou para o lote da tela de autorizações.

O reservado do envio (iPhone e Android) lê a lista direto do motor, sem as guardadas: lá a ordem recusada ou sem confirmação nunca contou. A exceção acima vale para o livre da troca, da ordem limite e da ponte.

## A espera ao editar e ao renovar

A ordem nova só é montada com a prova de que a antiga não executou, e a prova só vale com o bloco do cancelamento definitivo: de 6 a 13 minutos na Ethereum, até uns 20 na Arbitrum e na Base, uns 10 na Polygon e na Linea, até 2 na BNB e na Avalanche (`OneInchFinality.waitMinutes`). A prova fica (decisão: segurança). Desde 08/12/2026:

- a espera é dita ANTES, com os minutos da rede: no detalhe da ordem (Editar), no popup do "Renovar todas" e na revisão do cancelamento (`CancellationWait.notice`); a tela de espera diz os minutos e pede para deixar o app aberto (`CancellationWait.waitingText`);
- a tela não apaga sozinha enquanto espera (iPhone e Android); o bloqueio do app não mudou;
- no iPhone, fechar a revisão com a antiga já cancelada e a nova ainda não criada pede confirmação, e sair do app ou travar nesse meio agenda um aviso local ("Falta criar a ordem nova"), sem ativo nem valor; a carteira com passphrase e o modo calculadora ficam sem aviso, como nos outros;
- no Android, a edição no meio continua guardada no núcleo enquanto o processo vive (`edicaoSuspensa`), e a tela que volta retoma dali.

Ainda não existe (desenhado, não programado): enviar todos os cancelamentos do "Renovar todas" primeiro e esperar a finalidade uma vez só; e guardar a "ordem nova pendente" nos metadados cifrados para oferecer "O cancelamento confirmou. Criar a ordem nova agora?" depois de o app fechar. Hoje, se o processo morrer no meio da espera, a ordem antiga fica cancelada e a nova tem de ser criada à mão.

## O que a rede decide

O estado de cada lado sai da rede, nunca da API: `filledAmount(uid)` no GPv2Settlement (o menor de duas fontes) e `bitInvalidatorForOrder(dono, nonce)` na 1inch (as duas fontes concordando; senão, "aberta"). O que executou fica executado no registro. O vigia só lê e avisa: nada sai dele. Sem resposta da faixa de uma ordem da 1inch, a linha dela fica na lista como aberta e conta no que está preso (também no Enviar, que passa os registros locais): só a faixa fechada nas duas fontes a tira.

## Envio

Um plano só, assinado de uma vez: autorizações e embrulho, a ordem da CoW e a da 1inch. Nenhum cancelamento vai junto. A revisão mostra a taxa da rede de todas as transações do plano numa linha só (a autorização da 1inch inclusive), e a ordem só da 1inch mostra a taxa da autorização dela.

O registro que a gravação recusou duas vezes (antes e depois do envio) fica na memória do processo (`OneInchSigningMemory`) e na fila do próximo destravar, e a lista tenta gravá-lo de novo a cada leitura: sem ele, a da CoW apareceria como uma ordem simples, com o Editar, enquanto a da 1inch vive. Se o app fechar antes de gravar, o registro se perde, e a tela de concluída já tinha avisado.

Antes de enviar, com o aparelho destravado, o app grava nos metadados cifrados o registro da ordem da 1inch (`OneInchOrderRecord`: todos os campos da ordem assinada, o hash, a rede, a carteira, a faixa, o prazo e o UID da gêmea na CoW), o registro das gêmeas e a marca de que a carteira usou a 1inch nesta rede (`TradeEngine.oneInchSigning`). Nunca no arquivo do segundo plano. A gravação recusada não segura o envio, e a tela de concluída avisa. Se o envio parar antes de a ordem da 1inch sair do aparelho (`oneInchLeftDevice`), os registros saem. A carteira com passphrase grava como os outros registros dela; a fria com firmware 2.13.1.6 ou mais novo grava os mesmos registros, depois de as assinaturas do lote voltarem conferidas.

O motor transmite as transações, espera confirmar, envia a da CoW e só depois a da 1inch. Se a CoW recusar, a da 1inch não sai. Se a 1inch recusar ou não responder depois da CoW aceitar, a ordem fica na CoW e os registros ficam: a da 1inch já foi assinada e vale no contrato até o prazo. O registro da ordem sai quando a faixa fecha na rede (as duas fontes) ou o prazo passa, pela hora da rede (o menor tempo do último bloco de duas fontes, com uma hora de folga), nunca pelo relógio do aparelho; sem a hora da rede, o prazo não tira nada.

O arquivo do segundo plano (iOS `Ordens/ordens.json`, Android `no_backup/vigias/ordens.json`) guarda só a cópia mínima de cada gêmea (`DualLimitTwinWatchEntry`: o UID da CoW, que traz o dono, a rede, a faixa, o prazo e se o aviso já saiu), só para avisar. Nenhuma assinatura. A cópia sai quando o aviso sai, quando não há mais o que avisar ou no prazo. O arquivo de antes (o registro inteiro, ou as cópias com o cancelamento da CoW assinado de antes de 07/12/2026) é gravado de novo sem isso na primeira leitura (`DualLimitTwinWatchEntry.hasLegacyFields`). Nos metadados cifrados, as chaves antigas do registro das gêmeas são ignoradas na leitura e saem na próxima gravação.

Editar ou renovar as gêmeas confere a faixa da 1inch antes de cancelar a da CoW (o primeiro passo): aberta, executada ou encerrada sem prova possível, para ali. Só o bloco ainda não definitivo deixa de segurar esse passo; a prova da 1inch e a da CoW rodam antes da montagem da nova (seção "A prova do cancelamento da CoW"). A ordem de uma faixa com outro bit que não o 0 (`nonce` com o byte de baixo diferente de zero) não é da forma da Escalibur e não passa da conferência (`checkSolo`).

O aviso de executada da CoW de uma gêmea diz que a da 1inch pode ter executado também ou ainda valer, sempre que ela não está provadamente cancelada antes. "Renovar todas" com a 1inch escolhida: a ordem que não cabe nela diz "Esta vai só para a CoW" na tela da renovação.

## A API e a chave

Não há relay. Um Worker intermediário chegou a ser escrito, nunca foi publicado, e o código dele saiu do repositório. O app fala direto com `api.1inch.com`, um serviço de terceiro listado na política de privacidade, e a Escalibur continua sem servidor próprio.

A API do livro da 1inch exige chave. Ela não mora no repositório: `tools/segredos.py` a grava na hora do build, embaralhada, no pacote do app. Quem desmontar o app acha a chave, então ela deve ser tratada como pública: só dá a cota de leitura e de envio de ordens do livro, nunca fundos nem dados, e o limite fica no painel da 1inch. Qualquer um pode gastar a cota e deixar a 1inch sem responder ao app: por isso a lista e o cancelamento saem do registro local. Se a 1inch for desligada de novo, a chave continua no pacote (`NO_APP`) até vencer toda ordem assinada por uma versão publicada (365 dias).

O app refaz cada ordem que volta da API e só aceita a que tem o hash recalculado igual, o dono como maker, a FeeTaker compilada como recebedor, o dono como recebedor final dentro da extensão, nenhum predicado e a forma da Escalibur (seção "A taxa da 1inch"). Uma API comprometida consegue esconder ou atrasar ordens, nunca mover fundos.

## O interruptor

`OneInchProtocol.enabled` (verdadeiro nesta versão): desligado, nada monta ordem da 1inch nova. O caminho de uma ordem já assinada (conferir, ler a faixa, a lista dos registros locais e da 1inch na conta que já a usou, o vigia das gêmeas, consultar pelo hash e cancelar na rede) usa `deployed` e não depende dele.

## A Escalibur Cold

Desde 09/12/2026 (firmware 2.13.1.6, ainda não publicado na data), a fria assina a ordem da 1inch, só nela e nas duas, sempre pelo lote v2 (`ColdBatch.package`): o aparelho nunca recebe a extensão, só o registro 13 (`ColdBatch.compactOneInch`), e monta sozinho a ordem inteira (maker = a conta do lote, receiver = a FeeTaker, a extensão com a conta como recebedor final e quem recebe a taxa compilado por rede, os traits da Escalibur e o `salt` da semente da ordem só da 1inch).

- **O registro 13.** 120 bytes mais 10 por endereço da whitelist (até 32): makerAsset 20, takerAsset 20, makingAmount 32, takingAmount 32, expiração 5, faixa 4, gêmea 1 (FF sozinha; senão o número do item da CoW com a mesma venda, contando todos os itens depois do registro 10), reservado 2, taxa do resolvedor 2 (em 1e5), numerador do desconto 1 (em 1e2) e tamanho da whitelist 1. O registro antigo de 116 bytes, sem a taxa, o firmware recusa. O byte da gêmea só serve para o aparelho mostrar que as duas são independentes, podem executar as duas e o dobro que sairia; nada assinado muda por ele.
- **Conferido byte a byte.** `ColdOneInchFirmwareVectorTests` (Kit) leva os vetores do teste do firmware (`core/tests/test_apps.ethereum.oneinch_order.py`): o registro, os traits, a extensão, o `salt` e o hash EIP-712 na Ethereum, na Arbitrum, na Avalanche e na Linea (quem recebe a taxa muda), sozinha na faixa 7, na Base com o teto de 1% e sem whitelist, e o vetor do SDK oficial. A volta: `ColdBatch.rebuild` refaz a ordem da mensagem do plano com os campos do registro e só aceita o digesto igual ao que o aparelho assina.
- **Quem liga.** `ColdBatch.signsOneInch`: a base 2.13.1 com o build 6 ou mais (`Features.build_version`) e o lote v2 anunciado (`Features.escalibur_batch` = 2), como a última busca das contas informou; a mesma comparação da tela da foto (`ColdPictureScreen.forFirmware`). Versão anterior, de outra base ou não informada: só a CoW, como antes, e o formulário diz numa linha que é preciso atualizar o firmware. O motor recusa por baixo a 1inch da fria sem essa marca (`LimitOrderRequest.coldSignsOneInch`).
- **O aceite.** A revisão das duas no app pede o mesmo aceite (as duas podem executar e saem duas vezes a quantidade), e o aparelho repete o aviso na página da ordem da 1inch. A lista "Para assinar" continua só da CoW: com a 1inch escolhida, a ordem vai sozinha pelo "Assinar agora".

## A taxa da 1inch (extensão FeeTaker)

O livro público da 1inch recusa a ordem sem taxa: no teste ao vivo de 29/11/2026, as duas formas antigas (recebedor = dono, sem interação) voltaram com HTTP 400 `INVALID_FEE`. O `/fee-info` do par diz o que ele exige: a extensão FeeTaker no endereço `extensionAddress`, a taxa `feeBps` e quem recebe a taxa (`protocolFeeReceiver`). Esta seção diz o que a extensão faz com o dinheiro, lido no código do contrato (`FeeTaker.sol`, `AmountGetterWithFee.sol`, `AmountGetterBase.sol` e `OrderMixin.sol` do limit-order-protocol, ramo master) e no SDK oficial (`@1inch/limit-order-sdk` 5.4.4).

### O caminho do dinheiro

A ordem passa a ter `receiver` = o contrato FeeTaker e o bit 251 (pós-interação) ligado. A extensão grava os mesmos dados de taxa em três lugares: `MakingAmountData` e `TakingAmountData` (o AmountGetterWithFee, que calcula quanto quem executa paga) e `PostInteractionData` (o repasse). No preenchimento, `OrderMixin._fill`, numa transação só:

1. confere a validade (e o predicado, que a Escalibur nunca grava);
2. calcula o `takingAmount` pelo AmountGetterWithFee: `ceil(takingAmount da ordem × (100000 + taxa) / 100000)`;
3. tira do dono exatamente o `makingAmount` (sem preenchimento parcial, o contrato exige o valor inteiro) e manda a quem executa;
4. tira de quem executa o `takingAmount` com a taxa e manda à FeeTaker;
5. chama `FeeTaker.postInteraction`, que separa a taxa (`takingAmount × taxa / (100000 + taxa)`, para baixo) para `protocolFeeReceiver` e manda o resto, numa `safeTransfer`, ao recebedor gravado na extensão: o dono.

### O que o código garante

- **O dono nunca recebe menos que o `takingAmount` da ordem.** A taxa vai por cima: quem executa paga `T × (1 + f)` arredondado para cima, e o repasse é `pago − pago × f / (1 + f)` arredondado para baixo na taxa, que dá no mínimo `T`. Vale também no outro caminho do contrato (quem executa diz quanto paga): para o `makingAmount` calculado dar o valor inteiro da ordem, o pagamento tem de cobrir `T × (1 + f)`. A conta está em `OneInchOrderTests.makerNeverGetsLess`, com 400 sorteios e taxas até o máximo de 16 bits. Exemplo do vetor do SDK: 3.500 USDC pedidos a 30 bps, quem executa paga 3.510,5 e o dono recebe os 3.500.
- **Quem paga a taxa é quem executa.** O dono assina o mesmo preço de antes e recebe o mesmo mínimo. O efeito para ele é outro: a ordem só executa quando o mercado cobre o preço dele mais a taxa (0,3% hoje), então pode executar mais tarde ou não executar. Na ordem nas duas isso favorece a CoW, sem mudar a segurança.
- **Se o repasse falhar, o preenchimento inteiro volta.** `postInteraction` roda dentro de `_fill`, na mesma transação; qualquer reversão (saldo insuficiente na FeeTaker, transferência recusada) desfaz também a saída do token do dono. Não existe estado em que o token saiu e a compra ficou parada na FeeTaker.
- **Ninguém mexe no que passa pela FeeTaker.** `postInteraction` só aceita chamada do Limit Order Protocol (`onlyLimitOrderProtocol`, imutável = o AggregationRouterV6), e só repassa o que aquele preenchimento acabou de trazer. A única outra saída é `rescueFunds`, do dono do contrato (a 1inch), para o que estiver parado lá; a compra do dono da carteira nunca fica parada lá entre transações. Um atacante que use a FeeTaker na ordem dele com um token de taxa na transferência só consegue fazer o preenchimento de outra ordem reverter por falta de saldo, nunca fazer o dono receber menos.
- **A whitelist não tira nada do dono.** Ela só decide quem paga menos taxa (o desconto `whitelistDiscountPercent`, hoje 0) e quem pode executar sem o token de acesso (`0xacce5500000f71a32b5e5514d1577e14b7aacc4a`). O contrato aplica o mesmo desconto ao calcular o que quem executa paga e ao separar a taxa, então o repasse continua no mínimo `T`, desde que a whitelist seja a mesma nos dois lugares. Uma whitelist hostil só pode deixar alguém pagar menos taxa à 1inch, ou deixar a ordem sem quem a execute. Por isso ela entra como dado (os 10 bytes de baixo de cada endereço, na ordem do `/fee-info`, como o SDK), com teto de 32 endereços (tamanho e gas), e a conferência exige os mesmos bytes nos três campos.
- **O que mexeria no dinheiro do dono, e por isso é barrado:** o recebedor final dentro da extensão diferente do dono; qualquer predicado; taxa diferente entre o AmountGetter e o repasse; whitelist diferente entre eles; qualquer coisa depois dos dados da taxa (no AmountGetter seria um contrato externo decidindo o valor; no repasse, uma chamada extra); outro contrato no lugar da FeeTaker; permit, pré-interação, sufixo ou `customData`. `OneInchProtocol.parseFeeExtension` só aceita a extensão que, refeita com os campos lidos, dá os mesmos bytes, e `OneInchOrderTests.extensionTampering` cobre cada caso.

### O que é constante e o que vem da API

O `/fee-info` foi lido uma vez em cada rede em 29/11/2026 (par USDC ou USDT contra o embrulhado da rede; na Base também o par invertido):

| Rede | `extensionAddress` | `protocolFeeReceiver` | `feeBps` | whitelist |
| --- | --- | --- | --- | --- |
| Ethereum (1) | `0xc0dfdb9e7a392c3dbbe7c6fbe8fbc1789c9fe05e` | `0x90cbe4bdd538d6e9b379bff5fe72c3d67a521de5` | 30 | 6 endereços |
| Arbitrum (42161) | o mesmo | `0x90cbe4bd…1de5` | 30 | 1 |
| Base (8453) | o mesmo | `0x90cbe4bd…1de5` | 30 | 1 (igual nos dois sentidos) |
| Polygon (137) | o mesmo | `0x90cbe4bd…1de5` | 30 | 1 |
| Avalanche (43114) | o mesmo | `0xcf6c654cf34ca18302cab5ce4121ffaea04fe92c` | 30 | 1 |
| BNB Chain (56) | o mesmo | `0x90cbe4bd…1de5` | 30 | 1 |
| Linea (59144) | o mesmo | `0x831a8b33c53dec177129bf73974c1e85ed8b259e` | 30 | 1 |

No código da rede, nas 7: a FeeTaker existe no mesmo endereço, sem proxy (slot EIP-1967 vazio), sem `DELEGATECALL` nem `SELFDESTRUCT`, com as funções `postInteraction`, `getMakingAmount`, `getTakingAmount`, `rescueFunds`, `owner`, `renounceOwnership` e `transferOwnership`, e os imutáveis: o Limit Order Protocol = `0x111111125421cA6dc452d289314280a0f8842A65`, o embrulhado da rede e o token de acesso acima. Cinco redes têm o mesmo código (fora os imutáveis); Avalanche e Linea, uma compilação diferente com as mesmas funções. O dono do contrato muda por rede.

Compilados no Kit (`OneInchProtocol.feeTaker`, `protocolFeeReceivers`): o endereço da FeeTaker e quem recebe a taxa em cada rede. Do `/fee-info`, a cada plano, só a taxa (de 1 a 100 bps; acima disso o app recusa), o desconto (0 a 100%, inteiro) e a whitelist. A taxa de integrador é sempre zero: se a 1inch pedir uma, o app recusa. Se o `extensionAddress` ou o `protocolFeeReceiver` da resposta não forem os compilados, nada é montado.

### Confianças novas, em relação à forma antiga (recebedor = dono, sem interação)

1. **O código da FeeTaker.** A compra passa por um contrato de terceiro antes de chegar ao dono. A garantia vem do código lido (acima) e de ele não ter proxy: a 1inch não consegue trocar a lógica no mesmo endereço. Se um dia o `/fee-info` apontar outro endereço, o app recusa até a constante ser revista.
2. **O dono do contrato (a 1inch).** Só tem `rescueFunds`, que alcança o que estiver parado na FeeTaker; a compra do dono da carteira entra e sai na mesma transação. Não alcança o token do dono nem a autorização dada ao AggregationRouterV6.
3. **O token comprado precisa aceitar duas transferências, sem perder valor.** Antes ia direto ao dono; agora vai à FeeTaker e dela ao dono. A FeeTaker repassa exatamente o valor que o tomador disse ter enviado (`_postInteraction`: as taxas mais `takingAmount - taxas`), então com um token que cobra taxa em cada transferência ela recebe menos do que repassa e o preenchimento reverte: a ordem ficaria aberta até vencer sem executar. Conferido em 08/12/2026 no fonte (FeeTaker.sol) e por simulação só de leitura com o KISHU na Ethereum, em duas fontes: de X enviados à FeeTaker chegam 98%, e o repasse de X reverte. Por isso o app não oferece ordem limite de COMPRA de token com taxa na transferência (seção "Os livros de um par"). O token que bloqueia transferências entre contratos também falha. Nenhum dos casos leva o token vendido sem pagar.
4. **A taxa muda quando a ordem executa.** Com 0,3% por cima, a ordem precisa de um preço de mercado 0,3% melhor que o pedido para alguém executar. A revisão diz isso.
5. **A whitelist vem da API.** Explicado acima: só muda quem tem desconto e quem pode executar.

O que não muda: a assinatura cobre o `salt`, e os 160 bits de baixo do `salt` são os de keccak(extensão), então a extensão inteira (o recebedor final, a taxa, a whitelist, a falta de predicado) está amarrada à assinatura. A extensão não pode ser trocada depois de assinada.

### A forma montada

Byte a byte como o SDK (`Sdk.createOrder` → `LimitOrderWithFee` → `FeeTakerExtension.build` com `customReceiver`), com os vetores em `OneInchOrderTests`:

- `makerTraits`: bits 255 (sem parcial), 251 (pós-interação) e 249 (extensão), prazo e nonce. A mesma para a ordem só da 1inch e para a gêmea.
- `receiver`: a FeeTaker.
- Extensão: `MakingAmountData` = `TakingAmountData` = FeeTaker (20 bytes) + `0000` (integrador) + `00` (parte do integrador) + taxa em 1e5 (2 bytes, 30 bps = `012c`) + numerador do desconto (1 byte, `64` sem desconto) + tamanho da whitelist (1 byte) + 10 bytes por endereço. `Predicate` vazio. `PostInteractionData` = FeeTaker + `01` (recebedor próprio) + 20 bytes zero (integrador) + quem recebe a taxa + o dono + os mesmos dados da taxa. O resto vazio.
- `salt`: os 160 bits de baixo de keccak(extensão); os 96 de cima de keccak da semente da ordem (a mesma na ordem só da 1inch e na gêmea). Sem o código de origem (`source`) do SDK.

O app lê de volta com o próprio `parseFeeExtension`, que recusa extensão com predicado.

### O que o livro respondeu (teste ao vivo de 29/11/2026, Base, USDC por WETH, conta descartável sem saldo)

- **Só a 1inch:** passou da taxa (`INVALID_FEE` sumiu) e da validação da ordem, e parou em `ORDER_INVALID`, "order is invalid with reason: not enough allowance". O livro confere a autorização ao AggregationRouterV6 na rede no momento do envio. Uma conta sem autorização não passa daí; o motor já envia a ordem só depois que a autorização exata confirmou.
- **Irmã da CoW (FeeTaker e predicado juntos):** `ORDER_VALIDATION_ERROR`, "invalid salt: lowest 160 bits should be extension hash". É a mesma recusa do SDK: o livro lê a ordem de volta como `LimitOrderWithFee`, que refaz a extensão só com a FeeTaker e descarta o predicado, e aí o `salt` deixa de bater. Não há campo da FeeTaker que guarde o predicado. **Com o livro público como está, a irmã com predicado não entra.** Decisão do dono no mesmo dia: as gêmeas sem predicado e sem regra de saldo inteiro, descritas no começo deste documento.
