# Ordem limite na CoW e na 1inch

Pedido do dono em 29/11/2026: a ordem limite pode ir só para a CoW, só para a 1inch ou para as duas, e quando vai para as duas "a que executar primeiro, leva".

**Nesta versão a 1inch está desligada** (`OneInchProtocol.enabled` falso, no Kit). O livro de ordens da 1inch passou a exigir a extensão FeeTaker nas ordens, e as da Escalibur ainda não a carregam. Até isso entrar, a ordem limite vai só para a CoW, nenhum caminho do app chama a API da 1inch e a chave dela não vai no pacote. O que está descrito abaixo é o desenho que volta quando a 1inch for religada.

## O que impede vender duas vezes

Nada aqui depende do app ficar aberto, nem das APIs.

1. **A CoW executou primeiro.** A ordem da 1inch carrega um predicado, conferido pelo próprio contrato da 1inch no preenchimento: `eq(0, arbitraryStaticCall(GPv2Settlement, filledAmount(uid da CoW)))`. Qualquer preenchimento da CoW, mesmo parcial, e também o cancelamento dela na rede (que grava o máximo em `filledAmount`), invalidam a da 1inch. Os bytes do predicado, da extensão, do salt, dos makerTraits e do hash são os do SDK oficial (`@1inch/limit-order-sdk` 5.x), com o teste `OneInchOrderTests`.
2. **A 1inch executou primeiro.** A ordem dupla só existe quando o valor é o saldo inteiro do token (lido pelo maior de duas fontes) e não há outra ordem aberta vendendo o mesmo token, nem na CoW nem na 1inch. A da 1inch é inteira, de uma vez: depois dela não sobra nada para a CoW.
3. **Autorizações exatas.** A da CoW (VaultRelayer) e a da 1inch (AggregationRouterV6) ficam cada uma no valor da ordem, nunca ilimitadas.
4. **Saldo que sobe depois.** Se chegar mais do token com as duas abertas, as duas passam a poder executar. A lista de ordens abertas avisa para cancelar uma.

## Numeração da 1inch

A ordem sem preenchimento parcial usa o invalidador por bits do contrato: o mesmo bit liga quando ela é preenchida e quando é cancelada. Para a rede provar o que aconteceu, cada ordem da Escalibur usa uma faixa sorteada só dela (`nonce = faixa << 8`, bit 0). O cancelamento sempre liga os bits 0 e 1, numa transação `cancelOrders`. Palavra 1: preenchida. Palavra 3: cancelada pelo dono. Outra com o bit 0: encerrada por fora da Escalibur. Nada fica guardado no aparelho, o que serve à fria.

## O que a rede decide

O estado de cada lado sai da rede, em duas fontes, nunca da API: `filledAmount(uid)` no GPv2Settlement e `bitInvalidatorForOrder(dono, faixa)` na 1inch. Na dúvida, vale "aberta". A CoW só aparece como vencida pela irmã com a prova de que a 1inch preencheu.

## Envio

Um plano só, assinado de uma vez: autorizações e embrulho, a ordem da CoW, a ordem da 1inch. O motor transmite as transações, espera confirmar, envia a da CoW e só depois a da 1inch. Se a CoW recusar, a da 1inch não sai. Se a 1inch recusar depois da CoW aceitar, a ordem fica só na CoW.

## A API e a chave

Não há relay. Um Worker intermediário chegou a ser escrito, nunca foi publicado, e o código dele saiu do repositório. O app fala direto com `api.1inch.com`, um serviço de terceiro listado na política de privacidade, e a Escalibur continua sem servidor próprio.

A API do livro da 1inch exige chave. Ela não mora no repositório: `tools/segredos.py` a grava na hora do build, embaralhada, no pacote do app. Quem desmontar o app acha a chave, então ela deve ser tratada como pública: só dá a cota de leitura e de envio de ordens do livro, nunca fundos nem dados, e o limite fica no painel da 1inch. Com a 1inch desligada, a chave não vai no pacote.

O app refaz cada ordem que volta da API e só aceita a que tem o hash recalculado igual, o dono como maker e recebedor e uma das duas formas da Escalibur. Uma API comprometida consegue esconder ou atrasar ordens, nunca mover fundos.

## O que ainda não existe

- A extensão FeeTaker nas ordens da 1inch, que o livro exige. Sem ela a 1inch fica desligada, e a ordem dupla e a ordem só na 1inch não aparecem.
- A ordem recusada pela API depois de a assinatura sair: hoje a tela trata como "nada aconteceu", mas a ordem assinada continua válida no contrato até vencer. Falta oferecer, na mesma tela, o cancelamento na rede, e permitir cancelar uma ordem antiga da 1inch mesmo com ela desligada.
