# Motores de envio, troca e histórico

Os motores (`Kit/Sources/EscaliburEngines`) juntam o leitor de cada rede
(EscaliburNetwork) e o planejador (EscaliburChains). Nenhum assina, nenhum abre cofre:
o `verificar.sh` recusa segredo, cofre, assinador e `SigningPlan(` fora das redes. E
nenhum motor escreve a revisão de um plano: juntar planos (a divisão EVM, a linha de
confiança antes da oferta no XRP Ledger) é só dos compositores de EscaliburChains
(`TradePlanner.combineSplit`, `XRPLPlanner.combineTrustlineAndOffer`), que derivam tipo,
título e linhas das partes e recusam envio dentro de troca ou ordem.

Todo plano diz o que sai (`review.outgoing`) e, na troca e na ordem, o mínimo que entra
(`review.incomingMinimum`) e quem recebe (`review.beneficiary`), tirados dos valores
gravados na transação, com o `Asset.id` da lista curada. O app confere contra o pedido.

Moeda custom (o dono adiciona colando o contrato; `CustomToken`, `TokenInspector`): o
`Asset.id` tem a mesma forma do da lista (rede e contrato, ou rede, código e emissor), e
a conferência é a mesma. Envio pela EVM (casas relidas em dois provedores, o próprio
contrato bloqueado como destino, `transfer` simulado), pela Solana (mint lido em dois
provedores com as casas salvas, `transferChecked`, extensões do Token-2022 recusadas como
em qualquer token) e pela Stellar (código e emissor salvos, linha do destino conferida).
Tron e TON enviam só TRX, TON e USDT; o XRP Ledger, só XRP: nelas a moeda custom aparece
e recebe, e o envio diz o motivo. Na troca, só a lista.

| Família | Envio | Histórico | Troca | Ordem limite |
|---|---|---|---|---|
| Bitcoin, Litecoin, Dogecoin | Varredura com gap limit endereço a endereço; troco no próximo índice livre, conferido em dois provedores; poeira fica de fora, e a revisão conta o que ficou | Sim | Não (pede ponte entre redes) | Não |
| EVM (13 redes) | Nativo e tokens da lista; a transação exata simulada com `eth_call` em dois provedores | Sim, menos Plasma, X Layer e Sonic (sem indexador público sem chave); a BNB pela Alchemy, com a chave gratuita do app; as falhas do dono e o BNB que um contrato manda numa transação dele (a volta de uma troca) são achados pelo nonce e pelo saldo em bloco antigo, sem trace, que o plano gratuito não tem | Velora, KyberSwap, LI.FI e De¹ onde cada router foi conferido, com divisão, recotação e `eth_simulateV1` em duas fontes; Ethereum pelos relays contra MEV. Não na Avalanche (sem duas fontes de simulação), na X Layer (nenhum agregador cota) nem na Celo (o CELO nativo também é ERC-20, e nenhum agregador cota a moeda nativa) | CoW na Ethereum, Arbitrum, Base, Polygon, BNB, Plasma e Linea |
| Solana | SOL e tokens da lista | Sim | Jupiter, montada localmente; o mínimo é o que a rota compilada garante, e a cotação é conferida contra o preço de referência | Não na v1 |
| XRP Ledger | Com tag; RequireDest lido; reserva de ativação | Sim | XRP e RLUSD pela DEX nativa: livro lido em dois servidores no mesmo ledger, OfferCreate tudo ou nada, linha de confiança aberta antes quando falta. RLUSD entrou na lista curada em 27/09/2026, emissor conferido em quatro fontes | OfferCreate, com prazo ou até cancelar |
| Stellar | XLM e ativos da lista com memo; SEP-29 lido; cria conta | Sim | Path payment cotado nas duas Horizons, rota só por XLM e ativos da lista | ManageSellOffer, sem prazo |
| Tron | TRX e USDT; conta com controle dividido recusada | Sim, com o envenenamento de zero USDT marcado | Não na v1 | Não |
| TON | TON e USDT; bounce conforme a conta, lida na toncenter e na tonapi | Sim | Não na v1 | Não |
| Sui | SUI, separado da moeda de gas; a transação exata simulada em dois provedores | Sim, pelo GraphQL da Sui Foundation | Não na v1 | Não |
| Cardano | ADA, das moedas só de ADA que a Koios e a Yoroi listam iguais; troco abaixo do mínimo recusado | Sim, pela Koios | Não na v1 | Não |
| Polkadot | DOT na Asset Hub por `transfer_keep_alive`; depósito existencial dos dois lados conferido | Sim, pelo indexador da Nova | Não na v1 | Não |
| NEAR | NEAR da conta implícita; conta com nome só se existir, lida em dois provedores; implícita nova criada pelo envio | Sim, pela FastNEAR | Não na v1 | Não |
| Aptos | APT por `aptos_account::transfer`, que cria a conta de destino; a transação exata simulada em dois provedores | Sim, pelo indexador da Aptos Labs | Não na v1 | Não |

Taxa da Escalibur: zero em todas as trocas, com teste por provedor.

## O que cada leitura exige

- **Nonce EVM**: `eth_getTransactionCount(pending)` em dois provedores. Sem a fila local
  do app (`PendingNonceQueue` no `SendRequest`, no `TradeRequest` e no
  `LimitOrderRequest`), as duas fontes têm de concordar; com ela, cada fonte tem de estar
  entre o primeiro nonce ainda em trânsito e o próximo da fila, e vale o da fila. As duas
  acima da fila (outro aparelho com a mesma frase) valem. Fila à frente do que ela mesma
  explica é recusada com frase própria.
- **Taxa EVM**: baseFee e gorjetas pela mediana de dois provedores (com dois, a média);
  gas pela menor de duas estimativas ou simulações, mais 20%; tetos por rede compilados
  (`EVMFeeProfile`; na BNB, 1 gwei). O envio de token avisa taxa acima de 3% do valor,
  pelo preço de mercado; sem preço, sem aviso.
- **Troca EVM**: em regra, o mínimo ancora fora do provedor. Com preço de referência do mercado
  (CoinGecko, ou a paridade entre dois stablecoins da lista), acima de 2% a revisão diz quanto, e a
  cotação mais de 5% pior não é recusada por preço (decisão do dono em 08/12/2026): a tela avisa com a
  porcentagem e só revisa com o aceite do dono; acima de 15% o aviso fica vermelho, com a perda em moeda.
  O aceite prende carteira, par, execução, mínimo e valor a pagar, e cai se o desvio muda de faixa ou
  piora mais de 1 ponto; o plano recusa sem ele (`TradeMarketGap`, `TradeBelowMarketAcceptance`). Sem referência, a troca usa duas
  cotações válidas e só escolhe a que garante o mínimo calculado da maior estimativa
  entre elas; no plano, a recotação tem de garantir pelo menos o mínimo que a tela
  mostrou. Com uma fonte só e sem referência, a cotação vem marcada sem comparação e só
  vira plano com o aceite do dono na tela, preso ao mínimo que ela mostrou (decisão do
  dono, 05/11/2026).
- **Prazo da troca EVM**: nenhum dos quatro routers confere prazo na função que a
  carteira aceita (fonte verificado conferido em 26/09/2026): a Augustus V6 da Velora, o
  MetaAggregationRouterV2 da KyberSwap fora do modo simples (que a carteira recusa), a
  GenericSwapFacetV3 da LI.FI e o OpenOceanExchange da De¹ conferem só o mínimo. A
  KyberSwap põe um prazo de 20 minutos nos dados do executor, mas o executor é opaco e
  sem código verificado, e a carteira não conta com ele. O mínimo protege o preço; a
  revisão diz "Prazo na cadeia: nenhum que a carteira consiga conferir" e que uma
  transação presa pode executar bem mais tarde, valendo só o mínimo (auditoria 2, B5).
  Um router que confira prazo teria o decodificador preenchendo `deadline`, e o
  validador só aceita de agora até 20 minutos.
- **Ordem limite na CoW**: uma ordem aberta por token vendido. A lista de ordens abertas
  vem só da API da CoW, porque o livro de ordens não está na cadeia. O teto é da cadeia:
  toda ordem de venda com saldo ERC-20 puxa o token pelo VaultRelayer, dentro da
  autorização do dono, e o plano deixa essa autorização exatamente no valor da ordem,
  aprovando quando falta e reduzindo quando sobra (no USDT da Ethereum, zera antes). A
  autorização lida tem de ser a mesma nas duas fontes. Uma ordem antiga que a API não
  mostre só executa dentro desse teto, e a revisão diz as duas coisas (auditoria 2, B4).
- **Troca na Solana**: a Jupiter propõe a rota; o preço de referência vem do oráculo do
  app, com os mesmos degraus (5% bloqueia, 2% avisa). Par que não é de dois stablecoins
  da lista, sem referência, é recusado. A simulação lê também as contas de token do dono
  nos mints da lista, e nenhuma pode perder saldo. Destino, conta de token e mint vêm de
  dois RPCs concordando.
- **Troca na Stellar**: as duas Horizons cotam, e as duas têm de responder; o `destMin`
  sai da maior cotação. A rota só passa por XLM e ativos da lista, conferida no leitor e
  no `StellarPlanner`. Preço de referência com os mesmos degraus, quando existe; sem ele,
  a troca segue com as duas cotações.
- **Taxa UTXO**: teto compilado por rede (500 sat/vB, 200 lit/vB, 10 DOGE/kB); duas
  fontes que não divergem mais de 3x (perto do piso da rede a comparação parte de 5x o
  piso); cada nível é o menor de duas fontes ou a mediana de três; aviso acima de 1% do
  valor. As moedas que a leitura deixou de fora (poeira, além do teto de leitura, sem
  prova da transação anterior) aparecem na revisão com quantidade e motivo, e "enviar
  tudo" só é dito quando o que fica para trás é poeira.
- **XRP Ledger**: Sequence, saldo e flags em dois servidores no mesmo ledger validado; o
  `LastLedgerSequence` parte desse ledger, e o `server_info` a mais de 10 ledgers dele é
  recusado.
- **TON**: o `seqno`, o status, o saldo e o código da conta do dono e da conta de
  destino, e o saldo, o dono e o mestre da carteira jetton de USDT vêm da toncenter e da
  tonapi, as duas respondendo e concordando (auditoria 2, B3). Status e código têm de
  ser iguais; o saldo é o menor dos dois; uma diferença rele as duas uma vez, 1,5 s
  depois, e a segunda vira "os provedores responderam diferente". Sem contingência de
  uma fonte só: com uma das duas fora do ar, nem a tela do destino nem o plano seguem.
- **Sui**: as moedas de SUI do dono (id, versão, digesto e saldo), o preço de referência
  do gas e a época vêm de dois dos três nós gRPC sem chave (Sui Foundation, Suiscan,
  NodeInfra), concordando; diferença relê uma vez. O orçamento sai da simulação de um envio
  de 1 MIST em dois provedores (o maior custo, mais 20%, teto de 0,05 SUI), e a transação
  exata é simulada de novo nos dois: o destino recebe o valor e o dono paga o valor e o gas,
  nada mais. Vale até o fim da época seguinte (`TransactionExpiration::Epoch`).
- **Cardano**: as moedas do endereço do dono, os parâmetros de taxa (`min_fee_a`,
  `min_fee_b`, `coins_per_utxo_size`, tamanho máximo) e a ponta da cadeia vêm da Koios e do
  backend da Yoroi, as duas respondendo. Entra no envio só a moeda que as duas listam com o
  mesmo valor, sem token e sem script de referência; mesma moeda com valor diferente, ou
  parâmetros diferentes, é recusa. A taxa é a mínima do tamanho exato da transação assinada,
  sob teto de 2 ADA, e o TTL é a ponta mais 900 slots (15 minutos), com a ponta a no máximo
  10 minutos do relógio pela contagem de slots da rede principal.
- **Polkadot**: o bloco de referência (o finalizado mais baixo de dois provedores, com o
  hash igual em dois), o runtime dele, as contas do dono e do destino (`System.Account`) e
  a taxa da transação exata vêm de dois dos quatro nós sem chave, concordando, no mesmo
  bloco. A era nasce nesse bloco e vale 256 blocos. `transaction_version` diferente da
  compilada, ou nó que não avalia a transação, param o envio. Resultado do envio pelo
  sidecar da Parity, depois de um nó achar a transação num bloco finalizado.
- **NEAR**: o bloco de referência (o final mais baixo de dois provedores, com o hash
  igual em dois, que vai na transação), a conta do dono, a chave de acesso dele (nonce e
  permissão), a conta de destino, o preço do gas e as regras do protocolo que entram na
  taxa e no saldo preso por armazenamento vêm de dois dos quatro nós sem chave,
  concordando, no mesmo bloco. A taxa segue a conta do nearcore, com a compra do gas do
  recibo a `min_gas_purchase_price` e a cobrança de conta nova; teto de 0,05 NEAR de
  reserva. Transmissão por `send_tx` esperando a inclusão; resultado por `tx` em dois.
- **Aptos**: sequência, chave de autenticação e saldo do dono, se o destino já tem loja de
  APT e o `chain_id` vêm de dois dos três nós REST sem chave (PublicNode, Sentio, Aptos
  Labs), na mesma versão do ledger, iguais; o preço do gas, igual nos dois, relê uma vez.
  O gas máximo sai da simulação de um envio de 1 octa em dois provedores (o maior, mais 20%,
  teto de 0,05 APT), e a transação exata é simulada de novo nos dois: o mesmo hash, e só a
  saída do valor da loja do dono e a entrada na loja do destino, mais a taxa. Vale até a
  hora do ledger mais 120 s, com o relógio a no máximo 2 minutos dela.
- **Vencimento**: na Solana, "venceu, pode enviar de novo" só com a altura finalizada de
  dois provedores 150 blocos além do `lastValidBlockHeight` e o histórico dos dois sem a
  transação. Na Tron, pela hora do último bloco solidificado em dois provedores (a
  menor), nunca pelo relógio do aparelho; o plano é recusado com o relógio a mais de 2
  minutos do bloco da rede.

Leituras que ainda vêm de uma fonte só, sob teto ou faixa compilados: a taxa e a reserva
da Stellar e do XRP Ledger (`server_info`, `fee_stats`); o blockhash, o saldo e o preço de
prioridade da Solana; o bloco de referência, os recursos, os parâmetros, "destino é
contrato" e a energia estimada da Tron. Na TON, três, cada uma com o motivo em
`TONReader`: a taxa estimada (só a toncenter emula a mensagem; a taxa não entra na
mensagem e passa pelo teto `TONPlanner.feeCeiling`), o `get_wallet_address` (o plano usa o
endereço da carteira jetton calculado localmente, e a leitura só confere) e o histórico
(informativo).

## Ordens limite abertas e cancelamento

O `TradeEngine` lista as ordens abertas (`openOrders(account:)`) e monta o cancelamento
(`planCancel(_:walletID:account:via:nonceQueue:)`), que vai para o `submit` de sempre.
Onde não há ordem limite, as duas lançam `SendEngineError.unavailable`.

| Rede | Lista | Cancela | Prazo |
|---|---|---|---|
| EVM (CoW) | API da CoW (única fonte do livro), UID conferido, só abertas, não invalidadas e no prazo | `invalidateOrder` na cadeia, garantido, com taxa (`.onchain`). O motor ainda sabe o pedido à CoW (`.offchain`, grátis e sem garantia), mas o app só oferece o da cadeia desde 11/10/2026 | De 1 hora a 30 dias, ou "até cancelar": 364 dias, perto do máximo de um ano que o livro da CoW aceita, com a data na revisão |
| XRP Ledger | `account_offers` em dois servidores no mesmo ledger | `OfferCancel`, depois de conferir que a oferta ainda está aberta | Opcional; sem prazo, a oferta fica até executar ou ser cancelada |
| Stellar | `/accounts/{G}/offers` nas duas Horizons, juntas, com quantas viram cada oferta | `ManageSellOffer` com quantidade zero, com os ativos lidos da rede | Não existe: a oferta fica até executar ou ser cancelada |

Limites conhecidos, ditos na tela:
- Os provedores sem chave têm limite de taxa. Uma carteira muito usada (dezenas de
  endereços UTXO) pode esbarrar nele; a varredura vale um minuto para o envio e para a
  Atividade, e moeda que não paga a própria taxa não é baixada.
- Os nós veem o IP do aparelho e os endereços consultados, até existir um relay próprio.

Redes EVM da segunda leva (26/09/2026), com o que cada uma tem:

| Rede | chainId | RPCs sem chave | Histórico | Stablecoins | Troca | Ordem limite |
|---|---|---|---|---|---|---|
| Plasma | 9745 | Plasma, thirdweb, Tenderly | Não (o Routescan deixou de atender a rede em 01/12/2026, e a Alchemy não tem os métodos de histórico nela) | USDT0, USDC | KyberSwap | CoW |
| X Layer | 196 | OKX, dRPC, thirdweb | Não | USDT0, USDC | Não | Não |
| Linea | 59144 | Linea, PublicNode, dRPC | Blockscout | USDC | KyberSwap, De¹ | CoW |
| Unichain | 130 | Unichain, PublicNode, dRPC | Blockscout | USDC, USDT0 | Velora, KyberSwap, De¹ | Não |
| Sonic | 146 | Sonic Labs, PublicNode, dRPC | Não | USDC | KyberSwap, LI.FI | Não |
| Celo | 42220 | cLabs (forno), PublicNode, thirdweb | Blockscout | USDC, USDT | Não | Não |

Fontes e datas estão nos comentários de `Chain.swift`, `TokenRegistry.swift`, `Endpoints.swift`, `TradeAllowlist.swift` e `CoWProtocol.swift`.
