package app.escalibur.wallet.ui.trocar

import app.escalibur.wallet.ui.comp.MoedaQueVira
import app.escalibur.wallet.ui.comp.IndicadorDaTroca
import app.escalibur.wallet.ui.comp.Girando
import android.content.Intent
import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.nucleo.FalhaDoNucleo
import app.escalibur.wallet.ui.Autorizacao
import app.escalibur.wallet.ui.Formato
import app.escalibur.wallet.ui.comp.Aceite
import app.escalibur.wallet.ui.comp.LinhasDeRotuloEValor
import app.escalibur.wallet.ui.comp.BotaoPrimario
import app.escalibur.wallet.ui.carteira.CartaoDaLeitura
import app.escalibur.wallet.ui.carteira.LeituraDoContrato
import app.escalibur.wallet.ui.carteira.podeLerContrato
import app.escalibur.wallet.ui.comp.BotaoSecundario
import app.escalibur.wallet.ui.comp.BotaoTerciario
import app.escalibur.wallet.ui.comp.CabecalhoDeFolha
import app.escalibur.wallet.ui.comp.EnderecoEmBlocos
import app.escalibur.wallet.ui.comp.Faixa
import app.escalibur.wallet.ui.comp.Icone
import app.escalibur.wallet.ui.comp.Icones
import app.escalibur.wallet.ui.comp.LogoDaMoeda
import app.escalibur.wallet.ui.comp.TipoDeFaixa
import app.escalibur.wallet.ui.enviar.PedidoDePassphrase
import app.escalibur.wallet.ui.principal.Navegacao
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Altura
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Raio
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.util.Date

/**
 * T3 a T5 (e L2): a revisao da troca, da ordem limite ou do cancelamento, a assinatura e o
 * acompanhamento. A tela mostra o plano que o motor montou e validou, nunca a intencao. A troca e a
 * ordem que nao montam voltam para o formulario com o erro; o cancelamento fica aqui, com o tentar
 * de novo. `iniciar` pede ao nucleo o que revisar; `encerra`: a troca desta tela sai da memoria ao
 * fechar (a do cancelamento). `aoSair`: algo saiu (a edicao fecha a tela dela tambem).
 */
@Composable
fun RevisaoDaTroca(controle: ControleDaTroca, encerra: Boolean = false, aoSair: () -> Unit = {}, iniciar: suspend (ControleDaTroca) -> Unit) {
    val escopo = rememberCoroutineScope()
    // So depois de o pedido voltar: antes disso, o retrato ainda e o do formulario.
    var pediu by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) {
        iniciar(controle)
        pediu = true
    }
    DisposableEffect(Unit) {
        controle.telasNaFrente += 1
        onDispose { controle.telasNaFrente -= 1 }
    }
    if (encerra) DisposableEffect(Unit) { onDispose { controle.encerrar() } }
    val r = controle.retrato
    val etapa = r?.etapa ?: "formulario"
    LaunchedEffect(pediu, etapa) { if (pediu && etapa == "formulario") Navegacao.fechar() }
    val transmitindo = etapa == "enviando" || etapa == "esperandoCancelamento"
    // Esperando a rede (o cancelamento confirmar, ou ficar definitivo, que leva minutos): a tela nao apaga sozinha, porque
    // o texto pede para deixar o app aberto (revisao de 08/12/2026, como no iOS). O bloqueio do app continua o mesmo.
    // O envio tambem (14/12/2026, como no iOS): a espera da confirmacao antes da ordem pode levar minutos, e a tela apagada
    // no meio deixava o processo congelado com a ordem a meio caminho.
    val acesa = etapa == "enviando" || etapa == "esperandoCancelamento" || r?.esperaLonga == true
    val vista = LocalView.current
    DisposableEffect(acesa) {
        vista.keepScreenOn = acesa
        onDispose { vista.keepScreenOn = false }
    }
    // A rede de seguranca do envio (17/12/2026, Play 1016: a ordem nas duas parada em "4 de 4", sem Cancelar nem fechar).
    // 1) Ninguem mais espera a resposta da assinatura (a chamada acabou, ou a tela abriu com o envio no meio) e a etapa ainda e
    //    "enviando": o estado vem do nucleo, de 3 em 3 s, ate sair dela.
    LaunchedEffect(etapa, controle.trabalhando) {
        if (etapa != "enviando" || controle.trabalhando) return@LaunchedEffect
        while (controle.retrato?.etapa == "enviando" && !controle.perdida) {
            delay(3_000)
            controle.chamar("troca.estado")
        }
    }
    // 2) O teto do passo de um livro (um pedido com prazo, sem espera de bloco): 45 s parado no mesmo passo, o estado e lido do
    //    nucleo; ainda sem fim, a tela diz o incerto de verdade (a ordem pode ter sido criada) e deixa fechar, com a confirmacao.
    val passoDoEnvio = r?.progresso
    val chaveDoPasso = if (etapa == "enviando") "${passoDoEnvio?.titulo}|${passoDoEnvio?.contagem}" else null
    var semResposta by remember(chaveDoPasso) { mutableStateOf(false) }
    LaunchedEffect(chaveDoPasso) {
        if (chaveDoPasso == null || passoDoEnvio?.livro != true) return@LaunchedEffect
        delay(TETO_DO_LIVRO_MS)
        controle.chamar("troca.estado")
        val agora = controle.retrato
        if (agora?.etapa == "enviando" && "${agora.progresso?.titulo}|${agora.progresso?.contagem}" == chaveDoPasso) semResposta = true
    }
    // Sem resposta passado o teto: o nucleo continua sendo lido (o fim, quando vier, troca a tela).
    LaunchedEffect(semResposta) {
        while (semResposta && controle.retrato?.etapa == "enviando" && !controle.perdida) {
            delay(5_000)
            controle.chamar("troca.estado")
        }
    }
    var confirmandoFechar by remember { mutableStateOf(false) }
    // Transmitindo, esperando o cancelamento da edicao, ou com a assinatura em curso (`trabalhando`): a tela nao fecha. Passado o
    // teto sem resposta, fecha, com a confirmacao de que a ordem pode ter sido criada.
    // A troca desta tela que o nucleo nao tem mais (`perdida`): nada a esperar dela, e a tela deixa fechar com a confirmacao.
    val presa = (transmitindo || controle.trabalhando) && !semResposta && !controle.perdida
    /** Fecha sem o "troca.fechar" (o nucleo recusa no meio do envio): a ordem pode existir, e a lista e relida. */
    fun fecharSemResposta(conferir: Boolean) {
        confirmandoFechar = false
        Navegacao.fechar()
        ControleDasOrdens.reler()
        controle.fecharAoTerminar()
        aoSair()
        if (conferir) Navegacao.aba = app.escalibur.wallet.ui.principal.Aba.trocar
    }
    fun fechar() {
        if ((semResposta || controle.perdida) && (transmitindo || controle.trabalhando)) {
            confirmandoFechar = true
            return
        }
        if (presa) return
        val saiu = r != null && (r.etapa == "enviada" || r.etapa == "incerta" || r.cancelou)
        escopo.launch {
            controle.chamar("troca.fechar")
            // O nucleo recusa fechar no meio da transmissao (o retrato nao volta ao formulario): a tela fica. A troca que o nucleo
            // nao tem mais (`perdida`) nao volta nunca: a tela fecha, e a lista de ordens e relida.
            if (controle.retrato?.etapa != "formulario" && !controle.perdida) return@launch
            Navegacao.fechar()
            if (saiu) {
                ControleDasOrdens.reler()
                aoSair()
            }
        }
    }
    // Sempre ligado: desligado, o gesto de voltar caia no da raiz e fechava a tela no meio da transmissao. Editando ou
    // renovando, a ordem antiga saia cancelada e a nova nunca era criada; na fila ("Cancelar as duas", "Renovar todas"), a
    // fila parava com a gemea da CoW aberta (pentest final de 07/12/2026). Preso, o voltar nao faz nada.
    BackHandler(enabled = true) { fechar() }
    Column(Modifier.fillMaxSize().background(Paleta.vazio).statusBarsPadding().navigationBarsPadding()) {
        CabecalhoDeFolha("", if (presa) null else ({ fechar() }))
        Column(Modifier.weight(1f).fillMaxWidth().padding(horizontal = Espaco.margem).padding(bottom = Espaco.xs)) {
            val frases = r?.frases
            if (r == null || frases == null) {
                Spacer(Modifier.weight(1f))
                Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) { Girando(Paleta.tintaSuave, 20.dp) }
                Spacer(Modifier.weight(1f))
                return@Column
            }
            when (etapa) {
                "formulario", "montando" -> {
                    val falha = r.falhaDaMontagem
                    if (falha != null) NaoMontou(controle, r, frases, falha) else Espera(r, frases.passo, frases.montando, null)
                }
                "revisao" -> Revisao(controle, r, frases)
                // A ordem limite diz em que passo do envio esta (como no iOS): o titulo do passo e a contagem embaixo dele. A
                // etapa da edicao ("Etapa 2 de 2") continua em cima.
                "enviando" -> if (semResposta) SemResposta(r, frases, aoConferir = { fecharSemResposta(conferir = true) }) { confirmandoFechar = true }
                else Espera(r, frases.passo, r.revisao?.nota ?: t("Não feche o app até terminar."), r.progresso?.titulo ?: frases.enviando,
                                     contagem = r.progresso?.contagem,
                                     // O "Cancelar" (como no iOS): so nos passos de antes de a ordem ir a um livro. O nucleo decide
                                     // num ponto so; o toque que chega depois dele nao tem efeito.
                                     cancelar = if (r.progresso?.cancelavel == true) ({ escopo.launch { controle.chamar("troca.pararEnvio") }; Unit }) else null)
                "esperandoCancelamento" -> Espera(r, frases.passo, t("A ordem nova é montada depois que o cancelamento da antiga confirmar."),
                                                  t("Esperando o cancelamento confirmar na rede"))
                "enviada" -> Enviada(controle, r, frases) { fechar() }
                "incerta" -> Incerta(controle, r, frases) { fechar() }
                "recusada" -> Recusada(r, criarMesmoAssim = if (r.criarMesmoAssim) ({ escopo.launch { controle.chamar("troca.criarMesmoAssim") }; Unit }) else null) { fechar() }
            }
        }
    }
    if (confirmandoFechar) {
        app.escalibur.wallet.ui.comp.Confirmacao(
            t("A ordem pode ter sido criada"),
            t("A resposta não chegou. Confira em Ordens abertas antes de criar outra: criar de novo pode deixar duas ordens iguais."),
            t("Fechar mesmo assim"),
            aoConfirmar = { fecharSemResposta(conferir = true) },
            aoCancelar = { confirmandoFechar = false }, tituloDoCancelar = t("Continuar esperando"), destrutiva = false,
        )
    }
}

/** Quanto o passo do pedido a um livro espera antes de a tela dizer o incerto: o pedido tem prazo de 15 s, e a resposta lenta, 30 s. */
private const val TETO_DO_LIVRO_MS = 45_000L

/**
 * O passo do livro passou do teto sem resposta, e o nucleo ainda nao tem o fim (17/12/2026): o incerto de verdade, a lista para
 * conferir, e o fechar (com a confirmacao). O nucleo continua sendo lido; o fim, quando vier, troca a tela.
 */
@Composable
private fun ColumnScope.SemResposta(r: RetratoDaTroca, frases: RetratoDaTroca.Frases, aoConferir: () -> Unit, aoFechar: () -> Unit) {
    Spacer(Modifier.weight(1f))
    Icone(Icones.pergunta, Paleta.cautela, tamanho = 44.dp)
    Text(frases.incerto, style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(top = Espaco.md))
    Text(if (r.progresso?.umInch == true) t("A ordem está na CoW e pode estar também na 1inch, que não respondeu com certeza. Confira em Ordens abertas.")
         else t("A resposta não chegou. Confira em Ordens abertas antes de criar outra: criar de novo pode deixar duas ordens iguais."),
         style = estilo(Tipo.corpo), color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.xs))
    Row(Modifier.padding(top = Espaco.md), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.xs)) {
        if (!r.longe) Girando(Paleta.tintaSuave, 14.dp)
        Text(r.progresso?.titulo ?: frases.enviando, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
    }
    Spacer(Modifier.weight(1f))
    BotaoPrimario(t("Conferir"), acao = aoConferir)
    BotaoTerciario(t("Fechar"), Modifier.fillMaxWidth(), acao = aoFechar)
}

/** Montando ou enviando: as duas moedas e o texto, no meio da tela. */
@Composable
private fun ColumnScope.Espera(r: RetratoDaTroca, passo: String?, texto: String, titulo: String?, contagem: String? = null,
                               cancelar: (() -> Unit)? = null) {
    Spacer(Modifier.weight(1f))
    passo?.let { Text(it, style = estilo(Tipo.nota), fontWeight = FontWeight.SemiBold, color = Paleta.tintaSuave, textAlign = TextAlign.Center,
                      modifier = Modifier.fillMaxWidth().padding(bottom = Espaco.md)) }
    // As duas moedas no arco, com o cometa: no cancelamento, ele volta para a vendida.
    Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
        IndicadorDaTroca({ LogoDaTroca(r.revisaoVende) }, { LogoDaTroca(r.revisaoCompra) }, cancelando = r.alvo == "cancelamento")
    }
    if (titulo != null) Text(titulo, style = estilo(Tipo.titulo), color = Paleta.tinta, textAlign = TextAlign.Center,
                             modifier = Modifier.fillMaxWidth().padding(top = Espaco.lg))
    // O passo do envio da ordem limite: "1 de 2" embaixo do titulo (como no iOS).
    if (contagem != null) Text(contagem, style = estilo(Tipo.nota), fontWeight = FontWeight.SemiBold, color = Paleta.tintaSuave,
                               textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth().padding(top = Espaco.xs))
    Text(texto, style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center,
         modifier = Modifier.fillMaxWidth().padding(top = if (titulo == null) Espaco.lg else Espaco.xs))
    Spacer(Modifier.weight(1f))
    if (cancelar != null) BotaoSecundario(t("Cancelar"), Modifier.padding(bottom = Espaco.xs)) { cancelar() }
}

/** O cancelamento (ou a ordem nova depois dele) nao foi montado: o erro e o tentar de novo. */
@Composable
private fun ColumnScope.NaoMontou(controle: ControleDaTroca, r: RetratoDaTroca, frases: RetratoDaTroca.Frases, falha: String) {
    val escopo = rememberCoroutineScope()
    frases.passo?.let { Text(it, style = estilo(Tipo.nota), fontWeight = FontWeight.SemiBold, color = Paleta.tintaSuave, modifier = Modifier.padding(bottom = Espaco.sm)) }
    Text(frases.naoMontou, style = estilo(Tipo.titulo), color = Paleta.tinta)
    Faixa(TipoDeFaixa.falha, falha, Modifier.padding(top = Espaco.md))
    Spacer(Modifier.weight(1f))
    BotaoPrimario(t("Tentar de novo"), carregando = controle.trabalhando) { escopo.launch { controle.trabalhar("troca.remontar") } }
}

/** O que sai e o que entra, com as moedas. Sem os valores, a espera gira entre elas. */
@Composable
private fun Direcao(r: RetratoDaTroca, sai: String?, entra: String?) {
    val esperando = sai == null && entra == null
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.Top) {
        LadoDaDirecao(r.revisaoVende, sai, Modifier.weight(1f))
        Box(Modifier.width(36.dp).heightIn(min = 52.dp), contentAlignment = Alignment.Center) {
            if (esperando) Girando(Paleta.tintaSuave, 20.dp)
            else Icone(Icones.avancar, Paleta.tintaSuave, tamanho = 18.dp)
        }
        LadoDaDirecao(r.revisaoCompra, entra, Modifier.weight(1f))
    }
}

@Composable
private fun LadoDaDirecao(ativo: AtivoDaTroca?, quantia: String?, modifier: Modifier) {
    Column(modifier, horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
        LogoDaMoeda(ativo?.coingecko, ativo?.simbolo ?: "", 52.dp, rede = ativo?.rede, redeCoingecko = ativo?.redeCoingecko,
                    naoConferido = ativo?.conferido == false)
        if (quantia != null) Text(quantia, style = estilo(Tipo.nota), color = Paleta.tinta, textAlign = TextAlign.Center, maxLines = 2)
    }
}

@Composable
private fun ColumnScope.Revisao(controle: ControleDaTroca, r: RetratoDaTroca, frases: RetratoDaTroca.Frases) {
    val escopo = rememberCoroutineScope()
    val revisao = r.revisao ?: return
    var erro by remember { mutableStateOf<String?>(null) }
    // A leitura do contrato do token comprado fora da lista (o `TradeContractReading` do iOS), refeita a cada revisao, e o aceite do
    // risco alto. So soma aos avisos de cima: nenhum deles sai nem muda.
    val compra = r.revisaoCompra?.takeIf { frases.tipo != "cancelar" && !it.conferido && podeLerContrato(it.id) }
    // A revisao que muda (o plano renovado antes de vencer com outra revisao, item 5, como no iOS): a leitura e o aceite do
    // risco comecam de novo, como numa remontagem. O plano renovado com a mesma revisao nao muda a `epoca`, e o aceite fica.
    val epoca = revisao.epoca
    var leitura by remember(compra?.id, epoca) { mutableStateOf<JSONObject?>(null) }
    var aceitouRisco by remember(compra?.id, epoca) { mutableStateOf(false) }
    val consentimento = leitura?.optString("riskConsent")?.takeIf { leitura?.has("riskConsent") == true && it.isNotEmpty() }
    // A leitura que nao voltou (a chamada falhou, ou veio sem leitura depois do "lendo"): passado o prazo dela, a tela entrega
    // o cartao de falha com o "Tentar de novo" no lugar do "lendo", e o Confirmar para de girar. Erro de leitura nao
    // bloqueia, como no iOS. Antes o Confirmar girava para sempre (pentest final de 07/12/2026).
    var tentativaDaLeitura by remember(compra?.id, epoca) { mutableIntStateOf(0) }
    var leituraFalhou by remember(compra?.id, epoca) { mutableStateOf(false) }
    val lendo = compra != null && !leituraFalhou && (leitura == null || leitura?.optString("phase") == "reading")
    LaunchedEffect(compra?.id, epoca, tentativaDaLeitura, lendo) {
        if (!lendo) return@LaunchedEffect
        delay(PRAZO_DA_LEITURA_MS)
        leituraFalhou = true
        aceitouRisco = false
    }
    val esperaLeitura = lendo
    // A venda barrada no teste: a troca nao compra, sem caixa de aceite (como no iOS, pedido do dono em 08/12/2026).
    val recusaCompra = leitura?.optString("refusesTrade")?.takeIf { leitura?.has("refusesTrade") == true && it.isNotEmpty() }
    val barraPeloRisco = compra != null && (recusaCompra != null || (consentimento != null && !aceitouRisco))
    // A ordem nas duas: as duas podem executar, e o dono vende o dobro. A marca vive no nucleo, por plano: um plano novo chega
    // sem ela, e sem ela nada e assinado (o nucleo recusa de novo), como no iOS.
    val barraPeloAceite = revisao.aceite != null && !revisao.aceitou
    // A ordem igual a uma aberta criada ha poucos minutos (17/12/2026, Play 1016: a tentativa de antes ficou parada no ultimo
    // passo e criou as duas): a revisao diz antes de assinar, e o dono marca que quer outra para seguir.
    val igualAberta = revisao.igualAbertaHaMinutos
    var seguirComIgual by remember(epoca) { mutableStateOf(false) }
    val barraPelaIgual = igualAberta != null && !seguirComIgual
    Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(top = Espaco.md, bottom = Espaco.lg)) {
        frases.passo?.let { Text(it, style = estilo(Tipo.nota), fontWeight = FontWeight.SemiBold, color = Paleta.tintaSuave, modifier = Modifier.padding(bottom = Espaco.sm)) }
        if (revisao.sai != null || revisao.entra != null) Direcao(r, revisao.sai, revisao.entra)
        Text(revisao.titulo, style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(top = Espaco.lg))
        r.valorEmMoeda?.takeIf { frases.tipo != "cancelar" }?.let {
            Text(t("cerca de %@", Formato.valor(it, r.moeda)), style = estilo(Tipo.corpo), color = Paleta.tintaSuave, modifier = Modifier.padding(top = 2.dp))
        }
        if (revisao.enderecos.isNotEmpty()) Enderecos(revisao.enderecos, Modifier.padding(top = Espaco.lg))
        LinhasDeRotuloEValor(revisao.linhas, Modifier.padding(top = Espaco.lg))
        // O veredito sobre o que se compra logo depois das linhas do plano, com a caixa de aceite do risco alto dentro do cartao. Os
        // avisos do plano vem depois, todos, sem mudanca: a leitura so soma.
        if (compra != null && leituraFalhou) {
            // O mesmo cartao de falha do nucleo (`ContractReading.failedCard`), com os mesmos textos.
            CartaoDaLeitura(
                JSONObject().put("phase", "failed").put("tone", "caution").put("heading", t("Leitura do contrato"))
                    .put("title", t("Não deu para ler agora")).put("message", t("Sem a leitura, este token fica em Atenção."))
                    .put("lines", org.json.JSONArray()).put("retryTitle", t("Ler de novo")),
                Modifier.padding(top = Espaco.lg, bottom = Espaco.md),
                aoTentarDeNovo = {
                    leitura = null
                    leituraFalhou = false
                    tentativaDaLeitura += 1
                },
            )
        } else if (compra != null) {
            // Cada tentativa e uma leitura nova, do comeco.
            key(tentativaDaLeitura, epoca) {
                LeituraDoContrato(compra.id, Modifier.padding(top = Espaco.lg, bottom = Espaco.md), troca = r.alvo,
                                  instancia = r.instancia.takeIf { r.alvo != "aba" }, aoLer = { novo ->
                    // Leitura nova ou sem risco alto: o aceite de antes nao vale para ela.
                    if (novo.optString("phase") == "reading" || !novo.has("riskConsent")) aceitouRisco = false
                    leitura = novo.takeUnless { it.optBoolean("semLeitura") } ?: JSONObject().put("phase", "done")
                }) { mostrado ->
                    mostrado.optString("refusesTrade").takeIf { mostrado.has("refusesTrade") && it.isNotEmpty() }?.let {
                        Text(it, style = estilo(Tipo.nota), color = Paleta.baixa, modifier = Modifier.padding(top = Espaco.base))
                    }
                    mostrado.optString("riskConsent").takeIf { mostrado.has("riskConsent") && it.isNotEmpty() }?.let {
                        // Sem painel, como a leitura em volta (como no iOS).
                        Aceite(aceitouRisco, it, Modifier.padding(top = Espaco.base), fundo = Color.Transparent, respiro = 0.dp) { marcou ->
                            aceitouRisco = marcou
                        }
                    }
                }
            }
        }
        igualAberta?.let { minutos ->
            // 0: a igual sem a hora de criacao (o XRP Ledger, a Stellar; c-206, M1).
            val titulo = if (minutos > 0) t("Você já tem uma ordem igual aberta, criada há %lld min.", minutos) else t("Você já tem uma ordem igual aberta.")
            Faixa(TipoDeFaixa.risco, titulo, Modifier.padding(top = Espaco.md),
                  mensagem = t("Confira em Ordens abertas. Criar de novo deixa duas ordens iguais, e as duas podem executar."))
            Aceite(seguirComIgual, t("Criar outra ordem igual mesmo assim"), Modifier.padding(top = Espaco.sm), fundo = Paleta.trilho, raio = Raio.trilho,
                   respiro = Espaco.sm) { seguirComIgual = it }
        }
        // L4 (revisao de 17/12/2026): a lista das ordens desta rede nao respondeu a tempo. Nada a afirmar: uma linha neutra, e
        // nao o silencio que parecia dizer que nao ha ordem igual.
        if (igualAberta == null && revisao.igualNaoConferida) {
            Faixa(TipoDeFaixa.neutra, t("Não deu para conferir se você já tem uma ordem igual aberta."), Modifier.padding(top = Espaco.md))
        }
        revisao.aceite?.let { texto ->
            Aceite(revisao.aceitou, texto, Modifier.padding(top = Espaco.md), fundo = Paleta.trilho, raio = Raio.trilho, respiro = Espaco.sm) { marcou ->
                escopo.launch { controle.chamar("troca.aceitarRevisao", JSONObject().put("marcado", marcou).put("plano", revisao.plano)) }
            }
        }
        if (revisao.transacoes > 1) {
            // c-219: o texto vem do nucleo, pelo que a rede assina (a autorizacao na EVM, a linha de confianca no XRP Ledger).
            // Sem fundo nem contorno, so este cartao (pedido do dono, 19/12/2026), como no iOS.
            Faixa(TipoDeFaixa.neutra, revisao.tituloDasTransacoes, Modifier.padding(top = Espaco.md), mensagem = revisao.mensagemDasTransacoes,
                  semFundo = true)
        }
        // O impacto no preco a partir de 15% (09/12/2026, como no iOS): a revisao repete o aviso vermelho do formulario, com o
        // impacto e a perda medidos na rota do plano.
        revisao.impactoSevero?.let { impacto ->
            val perda = impacto.perda?.let { Formato.valor(it, r.moeda) } ?: impacto.perdaNoToken
            val aviso = if (perda != null) t("Esta troca perde %@ para o impacto no preço. Você recebe cerca de %@ a menos.", impacto.percentual, perda)
                        else t("Esta troca perde %@ para o impacto no preço.", impacto.percentual)
            Faixa(TipoDeFaixa.risco, aviso, Modifier.padding(top = Espaco.sm))
        }
        // Mais de 5% abaixo do preco de mercado: a revisao repete o aviso do formulario, com o desvio medido no plano; acima
        // de 15%, em vermelho e com a perda na moeda do dono (revisao final de 08/12/2026, como no iOS).
        revisao.abaixoDoMercado?.let { abaixo ->
            val perda = abaixo.perda?.let { Formato.valor(it, r.moeda) } ?: abaixo.perdaNoToken
            val aviso = if (abaixo.vermelho && perda != null)
                t("Esta cotação está %@ abaixo do preço de mercado. Você recebe cerca de %@ a menos.", abaixo.percentual, perda)
            else t("Esta cotação está %@ abaixo do preço de mercado.", abaixo.percentual)
            Faixa(if (abaixo.vermelho) TipoDeFaixa.risco else TipoDeFaixa.cautela, aviso, Modifier.padding(top = Espaco.sm))
        }
        for (aviso in revisao.avisos) Faixa(TipoDeFaixa.cautela, aviso, Modifier.padding(top = Espaco.sm))
        // c-218: a troca ou o envio anterior desta conta sem resposta da rede, em cautela. Nao e aceite e nao desliga o botao.
        if (frases.tipo == "troca") r.avisoSemResposta?.let { Faixa(TipoDeFaixa.neutra, it, semFundo = true, modifier = Modifier.padding(top = Espaco.sm)) }
        // Tirar o contrato instalado na conta (EIP-7702), na rede em que ele foi visto (08/12/2026), como no iOS.
        app.escalibur.wallet.ui.ajustes.BotaoDeRemoverContrato(revisao.removerContrato, Modifier.padding(top = Espaco.xs))
        // A troca e a ordem limite numa conta com outra chave no controle: o que for comprado chegaria nela (pedido do dono,
        // 15/11/2026, a forma mais segura), como no iOS. O nucleo recusa de novo na assinatura.
        revisao.fechada?.let { Faixa(TipoDeFaixa.falha, it, Modifier.padding(top = Espaco.sm)) }
        (erro ?: revisao.erro)?.let { Faixa(TipoDeFaixa.falha, it, Modifier.padding(top = Espaco.md)) }
    }
    // Risco alto: laca branca, nunca lima (tela com risco alto nao tem lima).
    BotaoPrimario(frases.confirmar, Modifier.padding(top = Espaco.sm), ligado = revisao.fechada == null && !barraPeloRisco && !barraPeloAceite && !barraPelaIgual,
                  carregando = controle.trabalhando || esperaLeitura, claro = compra != null && consentimento != null) {
        if (esperaLeitura || barraPeloRisco || barraPeloAceite || barraPelaIgual) return@BotaoPrimario
        escopo.launch {
            erro = null
            erro = assinar(controle, r, frases, revisao.titulo, criarIgual = igualAberta != null && seguirComIgual)
        }
    }
}

/** Quanto a revisao espera a leitura do contrato antes de entregar o cartao de falha: o prazo da leitura no nucleo e de 20 s. */
private const val PRAZO_DA_LEITURA_MS = 30_000L

/** Os enderecos e contratos (a propria conta, o contrato da troca, quem fica autorizado), atras de um toque. */
@Composable
internal fun Enderecos(linhas: List<Pair<String, String>>, modifier: Modifier = Modifier) {
    var aberto by remember { mutableStateOf(false) }
    val forma = RoundedCornerShape(Raio.cartao)
    Column(modifier.fillMaxWidth().clip(forma).background(Paleta.corpo).border(1.dp, Paleta.borda, forma).animateContentSize()) {
        Row(
            Modifier.fillMaxWidth().heightIn(min = Altura.linhaCompacta).clickable { aberto = !aberto }.padding(horizontal = Espaco.md),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
        ) {
            Icone(Icones.documento, Paleta.tintaSuave, tamanho = 16.dp)
            Text(if (linhas.size == 1) t("Ver o endereço") else t("Ver endereços e contratos (%lld)", linhas.size), style = estilo(Tipo.linha),
                 color = Paleta.tinta, modifier = Modifier.weight(1f))
            Icone(if (aberto) Icones.acima else Icones.abaixo, Paleta.tintaApagada, tamanho = 12.dp)
        }
        if (aberto) {
            Column(Modifier.padding(start = Espaco.md, end = Espaco.md, bottom = Espaco.md), verticalArrangement = Arrangement.spacedBy(Espaco.md)) {
                for ((rotulo, valor) in linhas) {
                    Column(verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                        Text(rotulo, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                        if (valor.length >= 26 && !valor.contains(" ")) EnderecoEmBlocos(valor)
                        else Text(valor, style = estilo(Tipo.mono), fontWeight = FontWeight.Bold, color = Paleta.tinta)
                    }
                }
            }
        }
    }
}

/**
 * Assina e transmite. A carteira com passphrase pede ela antes da biometria ou do PIN, tambem no
 * cancelamento, que assina e, sem a passphrase no cofre (05/11/2026), nao tem como sem ela; o nucleo
 * confere dentro do assinador. Devolve o texto do erro, ou nil.
 */
/** `criarIgual`: a marca "Criar outra ordem igual mesmo assim", que vai no pedido: sem ela o nucleo nao assina a ordem igual a uma aberta (L-3). */
private suspend fun assinar(controle: ControleDaTroca, r: RetratoDaTroca, frases: RetratoDaTroca.Frases, motivo: String,
                            criarIgual: Boolean = false): String? {
    if (r.semConferencia) return t("Esta versão do app não consegue conferir a passphrase desta carteira, e ela não assina aqui. As palavras com a passphrase continuam abrindo a carteira em qualquer carteira BIP-39.")
    var passphrase: PedidoDePassphrase.Resposta? = null
    if (r.pedePassphrase) {
        val pedido = if (frases.tipo == "cancelar") {
            t("Para cancelar a ordem de %@, digite a passphrase. Depois vem a biometria ou o PIN, como sempre.", r.nomeDaCarteira)
        } else null
        // Toda assinatura oferece a folga, cancelar ordem tambem (pedido do dono, 08/11/2026): ela so comeca depois de o
        // assinador conferir a passphrase, e a biometria ou o PIN continuam.
        passphrase = PedidoDePassphrase.pedir(r.nomeDaCarteira, pedido, ofereceFolga = true) ?: return null
    }
    val naoSaiu = when (frases.tipo) {
        "limite" -> t("A ordem não saiu. Nada foi debitado.")
        "cancelar" -> t("O cancelamento não saiu. A ordem continua aberta.")
        else -> t("A troca não saiu. Nada foi debitado.")
    }
    controle.trabalhando = true
    try {
        // A passphrase vai para o nucleo antes do PIN, num buffer seguro dele, e a daqui sai zerada ja: assinar e transmitir
        // estao na mesma chamada, e a copia daqui vivia ate o fim da transmissao (05/11/2026). Entregue com o app ja no
        // fundo, ela sai e nada segue: o PIN abriria no fundo.
        passphrase?.let { Api.comSegredo("passphrase.entregar", JSONObject(), it.bytes) }
        if (passphrase != null && !app.escalibur.wallet.ui.Ciclo.primeiroPlano) return null
        Autorizacao.tentando(motivo) { credencial ->
            // O plano que a tela mostra: renovado em silencio com outra revisao, o nucleo nao assina (item 5, como no iOS).
            val corpo = JSONObject().put("credencial", credencial.json()).put("alvo", controle.alvo).put("plano", r.revisao?.plano ?: "")
                .put("criarIgual", criarIgual)
            // Achado 1 da auditoria de 0fa31e71: so a troca desta revisao assina, mesmo com outra tela do mesmo alvo por cima.
            if (controle.alvo != "aba" && r.instancia.isNotEmpty()) corpo.put("instancia", r.instancia)
            passphrase?.folga?.let { corpo.put("folga", it) }
            // Play 1016 (17/12/2026), a ordem nas duas parada em "4 de 4": o primeiro "enviando" tira a revisao (e o escopo que
            // lancou esta chamada) da composicao, e a resposta, o unico caminho do fim ate ali, caia com o cancelamento. Agora a
            // chamada e a aplicacao do retrato final nao sao canceladas, e so valem para a troca que assinou.
            withContext(NonCancellable) { controle.aplicar(Api.comSegredo("troca.assinar", corpo, *credencial.partes()), r.instancia) }
        }
        return null
    } catch (falha: FalhaDoNucleo) {
        controle.chamar("troca.estado")
        return when (falha.codigo) {
            "passphrase.errada" -> t("A passphrase não confere. Nada foi assinado. Escreva igual ao que você anotou: maiúscula, acento e espaço contam.")
            "passphrase.espera" -> t("Muitas passphrases erradas. Tente de novo às %@.", Formato.relogio(Date(falha.dados.optDouble("ate", 0.0).toLong())))
            "envio.pedePassphrase" -> t("A folga da passphrase acabou. Toque de novo para enviar.")
            "envio.motor" -> falha.dados.optString("mensagem", "").ifEmpty { null } ?: naoSaiu
            else -> Autorizacao.mensagemDeRecusa(falha) ?: naoSaiu
        }
    } finally {
        passphrase?.bytes?.fill(0)
        if (passphrase != null) runCatching { app.escalibur.wallet.nucleo.Nucleo.chamar("passphrase.descartar", "{}") }
        controle.trabalhando = false
    }
}

// MARK: Depois de enviar

@Composable
private fun ColumnScope.Enviada(controle: ControleDaTroca, r: RetratoDaTroca, frases: RetratoDaTroca.Frases, aoConcluir: () -> Unit) {
    val contexto = LocalContext.current
    val resultado = r.resultado
    // O saldo novo: a carteira rele as redes, e a troca pergunta pela confirmacao (ou, na CoW,
    // pelo preenchimento da ordem) ate terminar. A ordem limite espera o preco: o andamento fica
    // em Ordens abertas.
    LaunchedEffect(Unit) { runCatching { Api.objeto("saldos.atualizar", JSONObject().put("forcar", true)) } }
    LaunchedEffect(resultado?.id) {
        if (resultado == null || frases.tipo == "limite") return@LaunchedEffect
        // C9 (08/12/2026, como no iOS): a primeira leitura depois do primeiro bloco (12 s na Ethereum), depois a cada 4 s,
        // por ate 10 minutos.
        delay(resultado.primeiraLeituraMs)
        repeat((600_000 / resultado.leituraMs).toInt()) {
            controle.chamar("troca.acompanhar")
            if (controle.perdida) return@LaunchedEffect
            val agora = controle.retrato
            val fim = if (agora?.resultado?.ordem == true) agora.andamento?.estado.let { it != null && it != "aberta" }
                      else agora?.resultado?.situacao != "pendente"
            if (fim) {
                runCatching { Api.objeto("saldos.atualizar", JSONObject().put("forcar", true)) }
                return@LaunchedEffect
            }
            delay(resultado.leituraMs)
        }
    }
    Spacer(Modifier.weight(1f))
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
        // A troca imediata: a rede aceitar a transmissao nao quer dizer que a troca saiu. Ate a rede responder, a
        // espera, sem o visto; confirmada, o visto e "Troca concluida"; revertida no bloco, a falha (moeda com taxa,
        // 03/11/2026: o visto logo na transmissao parecia troca feita), como no iOS.
        val trocaImediata = frases.tipo == "troca" && resultado != null
        if (resultado?.ordem == true) {
            AndamentoDaOrdem(r)
        } else if (resultado?.situacao == "falhou") {
            Icone(Icones.falha, Paleta.baixa, tamanho = 44.dp)
            Text(if (trocaImediata) t("A troca falhou na rede") else t("A rede recusou o envio"), style = estilo(Tipo.titulo), color = Paleta.tinta,
                 modifier = Modifier.padding(top = Espaco.md))
            Text(resultado.detalhe ?: "", style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center, modifier = Modifier.padding(top = Espaco.xs))
            if (trocaImediata) {
                // So diz que o valor ficou quando nenhuma parte da troca saiu (a troca dividida pode ter saido em parte).
                Text(if (resultado.parcial) t("Parte da troca saiu antes da falha. Confira o saldo e a Atividade.")
                     else t("Moedas que cobram taxa na compra ou na venda costumam falhar assim. O que você vendia continua na carteira."),
                     style = estilo(Tipo.nota), color = Paleta.tintaApagada, textAlign = TextAlign.Center, modifier = Modifier.padding(top = Espaco.sm))
            }
        } else if (trocaImediata && resultado?.situacao != "confirmado") {
            IndicadorDaTroca({ LogoDaTroca(r.revisaoVende) }, { LogoDaTroca(r.revisaoCompra) }, parado = r.longe)
            Text(t("Troca enviada"), style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(top = Espaco.lg))
            Text(t("Esperando a rede confirmar. Pode fechar: a Atividade mostra o resultado."), style = estilo(Tipo.corpo), color = Paleta.tintaSuave,
                 textAlign = TextAlign.Center, modifier = Modifier.padding(top = Espaco.xs))
        } else {
            // A moeda da troca e o visto, girando como uma moeda jogada.
            MoedaQueVira({
                LogoDaMoeda(r.revisaoVende?.coingecko, r.revisaoVende?.simbolo ?: "", 80.dp, rede = r.revisaoVende?.rede,
                            redeCoingecko = r.revisaoVende?.redeCoingecko, anel = Paleta.corpo, naoConferido = r.revisaoVende?.conferido == false)
            })
            Text(if (trocaImediata) t("Troca concluída") else frases.feito, style = estilo(Tipo.titulo), color = Paleta.tinta, textAlign = TextAlign.Center,
                 modifier = Modifier.padding(top = Espaco.lg))
            if (!trocaImediata) {
                Text(frases.mensagemDoFeito, style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center,
                     modifier = Modifier.padding(top = Espaco.xs))
                // A dupla que ficou so na CoW: a 1inch recusou a parte dela, ou nao respondeu com certeza (como no iOS).
                r.notaDaEnviada?.let {
                    Text(it, style = estilo(Tipo.nota), color = Paleta.cautela, textAlign = TextAlign.Center, modifier = Modifier.padding(top = Espaco.sm))
                }
            }
            if (resultado?.situacao == "confirmado") {
                Row(Modifier.padding(top = Espaco.md), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                    Icone(Icones.vistoCheio, Paleta.alta, tamanho = 15.dp)
                    Text(resultado.detalhe ?: t("Confirmado na rede."), style = estilo(Tipo.nota), color = Paleta.tinta)
                }
            }
        }
    }
    Spacer(Modifier.weight(1f))
    // A ordem nas duas cuja parte da 1inch foi recusada ou ficou incerta: ela ja foi assinada e vale no contrato da 1inch ate o
    // prazo. O cancelamento na rede dela, como na ordem so da 1inch recusada (como no iOS).
    if (frases.tipo == "limite") r.ordemRecusada?.let { ordem ->
        BotaoSecundario(t("Cancelar ordem limite na cadeia"), Modifier.padding(bottom = Espaco.sm)) { Navegacao.cobrir { RevisaoDoCancelamento(ordem) } }
    }
    val url = resultado?.url
    if (url != null) {
        BotaoSecundario(t("Ver no %@", resultado.explorador)) {
            runCatching { contexto.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
        }
    }
    BotaoPrimario(t("Concluir"), Modifier.padding(top = Espaco.sm), acao = aoConcluir)
}

/** A troca pela CoW: o anel do preenchimento e o que ja chegou. */
@Composable
private fun AndamentoDaOrdem(r: RetratoDaTroca) {
    val andamento = r.andamento
    val fracao = andamento?.fracao ?: 0.0
    Box(Modifier.size(96.dp), contentAlignment = Alignment.Center) {
        Canvas(Modifier.size(96.dp)) {
            val traco = 6.dp.toPx()
            drawCircle(Paleta.trilho, style = Stroke(traco), radius = size.minDimension / 2 - traco / 2)
            // c-221: o preenchido sempre no lima do app, como o `FillRing` do iOS (`Palette.accent`).
            drawArc(Paleta.acento, -90f, (360 * fracao.coerceIn(0.0, 1.0)).toFloat(), false,
                    topLeft = Offset(traco / 2, traco / 2), size = Size(size.width - traco, size.height - traco), style = Stroke(traco, cap = StrokeCap.Round))
        }
        Text(percentual(fracao), style = estilo(Tipo.cabecalho), color = Paleta.tinta)
    }
    val titulo = when (andamento?.estado) {
        null -> t("Troca enviada")
        "preenchida" -> t("Troca concluída")
        "vencida" -> t("Prazo encerrado")
        "cancelada" -> t("Ordem cancelada")
        else -> if (fracao > 0) t("Preenchendo") else t("No leilão da CoW")
    }
    Text(titulo, style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(top = Espaco.lg))
    val texto = when {
        andamento == null -> if (r.semAndamento) t("Sem resposta da CoW agora. O andamento volta a aparecer sozinho, e as ordens abertas mostram o mesmo.")
                             else t("Lendo o andamento na CoW.")
        andamento.estado == "preenchida" -> t("Saiu inteira, pelo mínimo garantido de %@ ou mais. O saldo novo aparece em instantes.", andamento.garantido)
        andamento.estado == "vencida" || andamento.estado == "cancelada" ->
            if (fracao > 0) t("%@ foi preenchido. O restante continua na sua carteira.", percentual(fracao))
            else t("Nada foi preenchido. O valor continua na sua carteira.")
        else -> t("Cada parte sai pelo preço garantido ou melhor. %@", t("Pode fechar esta tela: o andamento fica em Ordens abertas."))
    }
    Text(texto, style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center, modifier = Modifier.padding(top = Espaco.xs))
    if (andamento != null && andamento.fracao > 0) {
        Text(t("Recebido %@", andamento.recebido), style = estilo(Tipo.linha), color = Paleta.tinta, modifier = Modifier.padding(top = Espaco.md))
        Text(t("Garantido no total: %@ ou mais", andamento.garantido), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
    }
}

/**
 * A CoW diz que recusou e disse por que: enviar de novo nao muda nada (01/11/2026). E a palavra dela
 * (auditoria de 03/11/2026): as notas dizem o que ja entrou na rede, e a ordem assinada pode ser
 * cancelada na cadeia, o unico jeito que nao depende da CoW. Como no iOS.
 */
@Composable
private fun ColumnScope.Recusada(r: RetratoDaTroca, criarMesmoAssim: (() -> Unit)? = null, aoFechar: () -> Unit) {
    Spacer(Modifier.weight(1f))
    Icone(Icones.fechar, Paleta.baixa, tamanho = 44.dp)
    Text(r.tituloDaRecusa ?: t("A CoW diz que recusou a ordem"), style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(top = Espaco.md))
    r.motivoDaRecusa?.let { Text(it, style = estilo(Tipo.corpo), color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.xs)) }
    for (nota in r.notasDaRecusa) Text(nota, style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.sm))
    Spacer(Modifier.weight(1f))
    r.ordemRecusada?.let { ordem ->
        BotaoSecundario(t("Cancelar ordem limite na cadeia"), Modifier.padding(bottom = Espaco.sm)) { Navegacao.cobrir { RevisaoDoCancelamento(ordem) } }
    }
    // C2 (como no iOS): o preco da ordem nova abaixo do mercado de agora, na etapa 2 da edicao: so com o aceite explicito.
    if (criarMesmoAssim != null) {
        BotaoPrimario(t("Criar mesmo assim"), Modifier.padding(bottom = Espaco.sm), acao = criarMesmoAssim)
        BotaoSecundario(t("Voltar"), acao = aoFechar)
    } else {
        BotaoPrimario(t("Voltar"), acao = aoFechar)
    }
}

/** Assinada e enviada sem resposta certa: so os mesmos bytes podem ir de novo, nunca outra. */
@Composable
private fun ColumnScope.Incerta(controle: ControleDaTroca, r: RetratoDaTroca, frases: RetratoDaTroca.Frases, aoFechar: () -> Unit) {
    val escopo = rememberCoroutineScope()
    val contexto = LocalContext.current
    LaunchedEffect(r.resultado?.id) {
        repeat(40) {
            delay(5_000)
            if (controle.retrato?.etapa != "incerta" || controle.perdida) return@LaunchedEffect
            controle.chamar("troca.acompanhar")
        }
    }
    Spacer(Modifier.weight(1f))
    Icone(Icones.pergunta, Paleta.cautela, tamanho = 44.dp)
    Text(frases.incerto, style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(top = Espaco.md))
    // Sem o "Enviar de novo" (so na etapa 2 de uma troca de ordem, com a antiga ja cancelada): o texto nao fala dele.
    Text(if (r.semReenvio) t("A ordem antiga foi cancelada. Uma tentativa anterior pode ter criado a ordem nova: confira as Ordens abertas e a Atividade antes de criar outra.")
         else t("A resposta não veio com certeza, e o que foi assinado pode já estar a caminho. Não monte de novo: enviar de novo usa os mesmos dados e não paga duas vezes. Confira na Atividade antes de qualquer outra operação."),
         style = estilo(Tipo.corpo), color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.xs))
    r.detalheIncerto?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaApagada, modifier = Modifier.padding(top = Espaco.sm)) }
    // A ordem que pode estar com a CoW: o que ja entrou na rede e o cancelamento na cadeia, como no iOS.
    if (r.ordemRecusada != null) {
        for (nota in r.notasDaRecusa) Text(nota, style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.sm))
    }
    Spacer(Modifier.weight(1f))
    r.ordemRecusada?.let { ordem ->
        BotaoSecundario(t("Cancelar ordem limite na cadeia"), Modifier.padding(bottom = Espaco.sm)) { Navegacao.cobrir { RevisaoDoCancelamento(ordem) } }
    }
    val resultado = r.resultado
    val url = resultado?.url
    if (url != null) {
        BotaoSecundario(t("Procurar no %@", resultado.explorador)) {
            runCatching { contexto.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
        }
    }
    // I2 da auditoria 9: o reenvio que o nucleo nunca mais manda (a tentativa gravada mudou, ou o registro da troca saiu) sai da tela.
    if (!r.semReenvio && !controle.perdida) {
        BotaoPrimario(t("Enviar de novo"), Modifier.padding(top = Espaco.sm), carregando = controle.trabalhando) {
            escopo.launch { controle.trabalhar("troca.retransmitir") }
        }
    }
    BotaoTerciario(t("Fechar e acompanhar na Atividade"), Modifier.fillMaxWidth(), acao = aoFechar)
}

/** A moeda de um lado do arco do cometa, no tamanho dele. */
@Composable
private fun LogoDaTroca(ativo: AtivoDaTroca?) {
    LogoDaMoeda(ativo?.coingecko, ativo?.simbolo ?: "", 56.dp, rede = ativo?.rede, redeCoingecko = ativo?.redeCoingecko, naoConferido = ativo?.conferido == false)
}
