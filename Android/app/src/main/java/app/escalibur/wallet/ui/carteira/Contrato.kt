package app.escalibur.wallet.ui.carteira

import android.content.Intent
import android.net.Uri
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.Crossfade
import androidx.compose.animation.core.tween
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.height
import androidx.compose.ui.semantics.stateDescription
import app.escalibur.wallet.ui.comp.movimentoReduzido
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.withStyle
import app.escalibur.wallet.ui.comp.Esqueleto
import app.escalibur.wallet.ui.comp.Girando
import app.escalibur.wallet.ui.comp.LinhasDeRotuloEValor
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.ui.App
import app.escalibur.wallet.ui.Formato
import app.escalibur.wallet.ui.comp.Avisos
import app.escalibur.wallet.ui.comp.BotaoPrimario
import app.escalibur.wallet.ui.comp.BotaoSecundario
import app.escalibur.wallet.ui.comp.EnderecoEmBlocos
import app.escalibur.wallet.ui.comp.Faixa
import app.escalibur.wallet.ui.comp.Icone
import app.escalibur.wallet.ui.comp.Icones
import app.escalibur.wallet.ui.comp.LogoDaMoeda
import app.escalibur.wallet.ui.comp.SecaoDoGrafico
import app.escalibur.wallet.ui.comp.TelaComBarra
import app.escalibur.wallet.ui.comp.TipoDeFaixa
import app.escalibur.wallet.ui.comp.esperasDoContrato
import app.escalibur.wallet.ui.comp.Transferencia
import app.escalibur.wallet.ui.principal.Aba
import app.escalibur.wallet.ui.principal.Navegacao
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Altura
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Raio
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import app.escalibur.wallet.ui.objetos
import app.escalibur.wallet.ui.textos
import app.escalibur.wallet.ui.trocar.ControleDaTroca
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.json.JSONObject

/** O aviso de todo token fora da lista conferida (o `TokenReasonText.anyoneCanCreate` do iOS). */
val qualquerUmCriaToken: String
    get() = t("Qualquer pessoa cria um token com qualquer nome e qualquer símbolo. Este não está na lista conferida da Escalibur: o nome e o símbolo foram escritos por quem criou o contrato. Não abra sites que aparecem no nome e não conecte esta carteira a nada que o token peça.")

/** Cada sinal de golpe (`TokenSafety.Reason`), pelo nome que o nucleo manda. */
fun textoDoMotivo(motivo: String): String = when (motivo) {
    "link" -> t("O nome ou o símbolo traz um site ou um @. É o jeito mais comum de levar alguém a uma página que pede a senha da carteira.")
    "bait" -> t("O nome usa isca: resgate, prêmio, bônus, airdrop, visite.")
    "imitation" -> t("O nome ou o símbolo imita o de uma moeda conhecida, com outro contrato.")
    "dust" -> t("Chegou uma quantia mínima sem você pedir. Serve para o endereço de quem mandou aparecer no seu histórico.")
    "flaggedBySource" -> t("A própria fonte da rede marca este token como golpe.")
    else -> t("O nome tem caracteres invisíveis ou que invertem o texto.")
}

/** Um ponto de lista com o icone a esquerda, na altura da primeira linha. */
@Composable
fun PontoDoToken(texto: String, icone: ImageVector, cor: androidx.compose.ui.graphics.Color, modifier: Modifier = Modifier) {
    Row(modifier, horizontalArrangement = Arrangement.spacedBy(Espaco.xs)) {
        Box(Modifier.width(18.dp).padding(top = 1.dp), contentAlignment = Alignment.TopCenter) { Icone(icone, cor, tamanho = 15.dp) }
        Text(texto, style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.weight(1f))
    }
}

/**
 * O contrato inteiro (ou o codigo e o emissor), para o dono conferir com a fonte oficial, com copiar e ver no explorador (o
 * `ContractPanel` do iOS). `token`: o que o nucleo devolve em "tokens.detalhe" e na leitura da moeda custom.
 */
@Composable
fun PainelDoContrato(token: JSONObject, modifier: Modifier = Modifier) {
    val contexto = LocalContext.current
    val referencia = token.optString("referencia").takeIf { it.isNotEmpty() && it != "null" } ?: return
    val rede = token.optString("rede")
    val redeNome = token.optString("redeNome")
    val no = rede == "xrpl"
    // Solto na pagina, como a leitura logo abaixo: sem fundo nem contorno (como no iOS).
    Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
        token.optString("codigo").takeIf { it.isNotEmpty() && it != "null" }?.let { codigo ->
            Text(t("Código da moeda"), style = estilo(Tipo.nota), color = Paleta.tintaApagada)
            Text(codigo, style = estilo(Tipo.monoPequeno), color = Paleta.tinta)
            Text(if (no) t("Emissor no %@", redeNome) else t("Emissor na %@", redeNome), style = estilo(Tipo.nota), color = Paleta.tintaApagada,
                 modifier = Modifier.padding(top = Espaco.xxs))
        } ?: Text(if (no) t("%@ no %@", token.optString("rotulo"), redeNome) else t("%@ na %@", token.optString("rotulo"), redeNome),
                  style = estilo(Tipo.nota), color = Paleta.tintaApagada)
        // Conta com nome (NEAR), tipo de moeda da Sui, numero de ativo: inteiro, sem quebrar em blocos que nao existem nele.
        if (referencia.length >= 26 && referencia.all { it.isLetterOrDigit() && it.code < 128 }) EnderecoEmBlocos(referencia)
        else Text(referencia, style = estilo(Tipo.mono), color = Paleta.tinta)
        Row(horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
            AcaoDoContrato(t("Copiar"), Icones.copiar) {
                Transferencia.copiar(contexto, referencia)
                Avisos.mostrar(t("Copiado. Confira o endereço inteiro com a fonte oficial do token."))
            }
            token.optString("explorador").takeIf { it.startsWith("https://") }?.let { url ->
                AcaoDoContrato(t("Ver no %@", token.optString("exploradorNome")), Icones.setaDiagonal) {
                    runCatching { contexto.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
                }
            }
        }
    }
}

@Composable
private fun AcaoDoContrato(titulo: String, icone: ImageVector, acao: () -> Unit) {
    Row(Modifier.heightIn(min = Altura.toque).clickable(onClick = acao), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        Icone(icone, Paleta.tinta, tamanho = 15.dp)
        Text(titulo, style = estilo(Tipo.nota), color = Paleta.tinta)
    }
}

/**
 * O aviso que o CoinGecko poe no token (dono do contrato pode bloquear venda, mudar taxa, cunhar), para o token que mostra
 * grafico pelo contrato (o `ContractNoticeBanner` do iOS). O texto vem em ingles, como o CoinGecko publica; o app nao traduz o
 * que nao escreveu.
 */
@Composable
fun AvisoDoContrato(id: String, modifier: Modifier = Modifier) {
    var aviso by remember(id) { mutableStateOf<String?>(null) }
    LaunchedEffect(id) {
        for (espera in esperasDoContrato) {
            if (espera > 0) delay(espera)
            // Sem erro, a resposta vale, com ou sem aviso; com erro (limite), de novo.
            val lido = runCatching { Api.objeto("mercado.avisoDoContrato", JSONObject().put("id", id)) }.getOrNull() ?: continue
            aviso = lido.optString("aviso").takeIf { lido.has("aviso") && !lido.isNull("aviso") && it.isNotBlank() }
            return@LaunchedEffect
        }
    }
    aviso?.let {
        Faixa(TipoDeFaixa.cautela, t("O CoinGecko marca este token com um aviso"), modifier,
              mensagem = t("O aviso, como o CoinGecko publica: “%@”", it))
    }
}

/**
 * A "Leitura do contrato" (o `ContractReadingSection` do iOS): o cartao vem montado do nucleo (`ContractReading`, no Kit, o mesmo do
 * iPhone) e o `CartaoDaLeitura` desenha. Ja no primeiro desenho o cartao diz que esta lendo, sem esperar a ponte; se a rede nao tem
 * leitura, ele some. Ao sair da tela, a leitura e cancelada pelo pedido (a espera da ponte nao para sozinha com a corrotina); nada e
 * guardado entre sessoes. `aoLer`: cada cartao novo, ou `{"semLeitura": true}`, para o adicionar moeda e a troca. `troca`: na revisao
 * da troca, o alvo dela (o nucleo le o token comprado e a compra na moeda da rede). `instancia`: a troca do nucleo que a revisao
 * mostra (achado 1 da auditoria de 0fa31e71): com outra tela do mesmo alvo por cima, a leitura continua sendo a desta. `rodape`: o
 * que vai dentro do cartao, no fim (a caixa de aceite da troca).
 */
@Composable
fun LeituraDoContrato(
    id: String, modifier: Modifier = Modifier, troca: String? = null, instancia: String? = null, aoLer: (JSONObject) -> Unit = {},
    rodape: @Composable ColumnScope.(JSONObject) -> Unit = {},
) {
    var cartao by remember(id, troca) { mutableStateOf(if (podeLerContrato(id)) cartaoLendo() else null) }
    var tentativa by remember(id, troca) { mutableIntStateOf(0) }
    // O "Ler de novo" tocado e a leitura nova correndo: o cartao do erro fica, com a seta girando no botao desligado, ate a
    // resposta (pedido do dono, 14/12/2026, como no iOS). Com as animacoes desligadas, sem giro: o "lendo" de sempre.
    var tentando by remember(id, troca) { mutableStateOf(false) }
    val parado = movimentoReduzido()
    val pedido = remember(id, troca, tentativa) { java.util.UUID.randomUUID().toString() }
    DisposableEffect(pedido) {
        onDispose { MainScope().launch { runCatching { Api.objeto("tokens.contrato.cancelar", JSONObject().put("pedido", pedido)) } } }
    }
    LaunchedEffect(pedido) {
        cartao?.let(aoLer)
        val corpo = JSONObject().put("id", id).apply {
            if (troca != null) put("troca", troca)
            if (troca != null && !instancia.isNullOrEmpty()) put("instancia", instancia)
        }
        val inicio = runCatching { Api.objeto("tokens.contrato.lendo", corpo) }.getOrNull() ?: JSONObject().put("semLeitura", true)
        aoLer(inicio)
        if (inicio.optBoolean("semLeitura")) {
            tentando = false
            cartao = null
            return@LaunchedEffect
        }
        // Quem esta em volta (adicionar moeda, revisao da troca) ja soube que a leitura recomecou; so o desenho do erro fica.
        val mantem = tentando && !parado && cartao?.optString("phase") == "failed"
        if (!mantem) cartao = inicio
        val lido = runCatching { Api.objeto("tokens.contrato.ler", corpo.put("pedido", pedido)) }.getOrNull()
        tentando = false
        if (lido == null || lido.optBoolean("cancelada") || lido.optBoolean("semLeitura")) {
            // Sem resposta nova: como antes, o "lendo".
            if (mantem) cartao = inicio
            return@LaunchedEffect
        }
        cartao = lido
        aoLer(lido)
    }
    val c = cartao ?: return
    CartaoDaLeitura(c, modifier, tentando = tentando, aoTentarDeNovo = {
        if (!tentando) {
            tentando = true
            tentativa += 1
        }
    }) { rodape(c) }
}

/** O token em EVM ou Solana, as redes com leitura (o `ContractReading.supports` do Kit), pelo id ("rede:contrato"). */
fun podeLerContrato(id: String): Boolean {
    val rede = id.substringBefore(":", "")
    val resto = id.substringAfter(":", "")
    return resto.isNotEmpty() && resto != "native" && !resto.contains(":") && Redes.rede(rede)?.familia in setOf("evm", "solana")
}

/** O "lendo" do primeiro desenho, com os mesmos textos do nucleo (o `ContractReading.readingCard` sem leitura anterior). */
private fun cartaoLendo(): JSONObject = JSONObject().put("phase", "reading").put("tone", "neutral").put("heading", t("Leitura do contrato"))
    .put("title", t("Lendo o contrato")).put("message", t("Leva alguns segundos.")).put("lines", org.json.JSONArray())
    .put("spinsInMark", true).put("showsSkeleton", true)

/**
 * O destino do envio que e contrato, na revisao do envio (o `DestinationContractReading` do iOS): o mesmo cartao, com o rotulo
 * "Contrato de destino" e o aviso "O destino e um contrato" como achado, que aparece ja enquanto le e tambem no erro. `aoMostrar`: o
 * cartao apareceu (a tela tira a faixa do aviso, que agora esta dentro dele). O nucleo so le na revisao e nunca bloqueia o envio.
 */
@Composable
fun LeituraDoDestino(chave: String, modifier: Modifier = Modifier, aoMostrar: (Boolean) -> Unit = {}) {
    var cartao by remember(chave) { mutableStateOf<JSONObject?>(null) }
    val pedido = remember(chave) { java.util.UUID.randomUUID().toString() }
    DisposableEffect(pedido) {
        onDispose { MainScope().launch { runCatching { Api.objeto("tokens.contrato.cancelar", JSONObject().put("pedido", pedido)) } } }
    }
    LaunchedEffect(pedido) {
        val inicio = runCatching { Api.objeto("tokens.destino.lendo") }.getOrNull()
        if (inicio == null || inicio.optBoolean("semLeitura")) {
            aoMostrar(false)
            return@LaunchedEffect
        }
        cartao = inicio
        aoMostrar(true)
        val lido = runCatching { Api.objeto("tokens.destino.ler", JSONObject().put("pedido", pedido)) }.getOrNull() ?: return@LaunchedEffect
        if (lido.optBoolean("cancelada") || lido.optBoolean("semLeitura")) return@LaunchedEffect
        cartao = lido
    }
    val c = cartao ?: return
    CartaoDaLeitura(c, modifier)
}

/**
 * A leitura do contrato (o `ContractReadingCardView` do iOS), solta na pagina: sem fundo, sem contorno e sem painel dentro. O grupo vem
 * do espaco e da letra: o rotulo pequeno, o veredito com a marca do nivel na frente e, pendurados na coluna da marca, a explicacao, os
 * achados e o teste de compra e venda. A cor so na marca, no traco de cada achado e no titulo do risco alto. Um desenho so em todas as
 * telas (detalhe do token, revisao da troca, destino do envio, adicionar moeda).
 */
@Composable
fun CartaoDaLeitura(
    c: JSONObject, modifier: Modifier = Modifier, aoTentarDeNovo: (() -> Unit)? = null,
    /** O "Ler de novo" tocado, com a leitura nova correndo: o botao gira e fica desligado. */
    tentando: Boolean = false,
    rodape: @Composable ColumnScope.() -> Unit = {},
) {
    fun texto(o: JSONObject, chave: String) = o.optString(chave).takeIf { o.has(chave) && !o.isNull(chave) && it.isNotEmpty() }
    val tom = c.optString("tone")
    val fase = c.optString("phase")
    // O nivel informativo ("Para saber", e o neutro sem sinal): sem o "i" na frente (pedido do dono, 17/12/2026, como no
    // iOS). O texto fica alinhado com o titulo, sem o vao da coluna da marca; atencao, risco alto, verde, erro e lendo seguem com a marca.
    val semMarca = !c.optBoolean("spinsInMark") && fase != "failed" && fase != "reading" && tom != "high" && tom != "caution" && tom != "clear"
    // A coluna da marca mais o vao: o texto abaixo do veredito comeca aqui.
    val recuo = if (semMarca) 0.dp else COLUNA_DA_MARCA + Espaco.xs
    val estiloDoTitulo = estilo(Tipo.cabecalho)
    // O meio da marca na altura do meio das maiusculas do veredito.
    val meioDasMaiusculas = with(LocalDensity.current) { (estiloDoTitulo.fontSize * 0.35f).toPx().toInt() }
    Box(modifier.fillMaxWidth()) {
        Crossfade(c.toString(), animationSpec = tween(180), label = "leitura") { _ ->
            Column(Modifier.fillMaxWidth().animateContentSize(tween(180))) {
                Column(Modifier.fillMaxWidth().semantics(mergeDescendants = true) { heading() }, verticalArrangement = Arrangement.spacedBy(Espaco.xxs)) {
                    Text(c.optString("heading"), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                        if (!semMarca) MarcaDoNivel(tom, fase, c.optBoolean("spinsInMark"),
                                                    Modifier.alignBy { it.measuredHeight / 2 + meioDasMaiusculas })
                        Text(c.optString("title"), style = estiloDoTitulo, color = if (tom == "high") Paleta.baixa else Paleta.tinta,
                             modifier = Modifier.weight(1f).alignByBaseline())
                        if (fase == "reading" && !c.optBoolean("spinsInMark")) {
                            Box(Modifier.alignBy { it.measuredHeight / 2 + meioDasMaiusculas }) { Girando(Paleta.tintaSuave, 16.dp) }
                        }
                    }
                }
                texto(c, "message")?.let {
                    Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.padding(start = recuo, top = Espaco.xs))
                }
                texto(c, "note")?.let {
                    Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave,
                         modifier = Modifier.padding(start = recuo, top = if (texto(c, "message") == null) Espaco.xs else Espaco.xxs))
                }
                if (c.optBoolean("showsSkeleton")) {
                    Column(Modifier.padding(start = recuo, top = Espaco.md).clearAndSetSemantics {}, verticalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                        Esqueleto(200.dp, 10.dp, cor = Paleta.controle, raio = Raio.selo)
                        Esqueleto(140.dp, 10.dp, cor = Paleta.controle, raio = Raio.selo)
                    }
                }
                val linhas = c.optJSONArray("lines").objetos()
                if (linhas.isNotEmpty()) {
                    Column(Modifier.padding(top = Espaco.md), verticalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                        for (linha in linhas) LinhaDoAchado(linha, semColuna = semMarca)
                    }
                }
                c.optJSONObject("saleTest")?.let { PainelDoTeste(it, Modifier.padding(start = recuo, top = Espaco.lg)) }
                val tentar = texto(c, "retryTitle")
                if (tentar != null && aoTentarDeNovo != null) {
                    BotaoLerDeNovo(tentar, tentando, Modifier.padding(start = recuo, top = Espaco.sm), aoTentarDeNovo)
                }
                rodape()
            }
        }
    }
}

/**
 * O "Ler de novo" do cartao que nao leu (o `ReadAgainButton` do iOS, pedido do dono, 14/12/2026): uma acao pequena do proprio
 * cartao, nao um botao de pagina. Capsula do tamanho do texto (36 dp, 14 dp dos lados), na coluna do texto do veredito, com o
 * fundo `trilho` e sem contorno, a seta circular na frente do rotulo em `nota` semibold, na cor da tinta. Lendo de novo: a seta
 * gira (parada com as animacoes desligadas) e o botao fica desligado. O toque vale 48 dp de altura, mais que o desenho.
 */
@Composable
private fun BotaoLerDeNovo(titulo: String, lendo: Boolean, modifier: Modifier = Modifier, acao: () -> Unit) {
    val interacao = remember { MutableInteractionSource() }
    val apertado by interacao.collectIsPressedAsState()
    val parado = movimentoReduzido()
    val giro = if (lendo && !parado) {
        rememberInfiniteTransition(label = "lerDeNovo").animateFloat(
            0f, 360f, infiniteRepeatable(tween(1200, easing = LinearEasing)), label = "giro",
        ).value
    } else 0f
    val cor = if (lendo) Paleta.tintaSuave else Paleta.tinta
    val lendoTexto = t("Lendo o contrato")
    Box(
        modifier
            .heightIn(min = Altura.toque)
            .clickable(interacao, indication = null, enabled = !lendo, role = Role.Button, onClick = acao)
            .semantics { if (lendo) stateDescription = lendoTexto },
        contentAlignment = Alignment.CenterStart,
    ) {
        Row(
            Modifier.height(36.dp).clip(CircleShape).background(if (apertado) Paleta.controle else Paleta.trilho).padding(horizontal = 14.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Icone(Icones.atualizar, cor, tamanho = 14.dp, modifier = Modifier.rotate(giro))
            Text(titulo, style = estilo(Tipo.nota).copy(fontWeight = FontWeight.SemiBold), color = cor, maxLines = 1)
        }
    }
}

/** A coluna da marca do nivel, a mesma do traco de cada achado. */
private val COLUNA_DA_MARCA = 20.dp

/**
 * A marca do nivel (o `LevelMark` do iOS), na frente do veredito e na linha dele: risco alto, octogono; atencao, triangulo; neutro,
 * um "i" solto; nenhum sinal de risco com a venda testada ("clear", pedido do dono, 14/12/2026), o check verde; erro, "?"; lendo, o
 * indicador girando. O glifo solto, sem fundo, na cor do nivel.
 */
@Composable
private fun MarcaDoNivel(tom: String, fase: String, girando: Boolean, modifier: Modifier = Modifier) {
    val cor = when (tom) {
        "high" -> Paleta.baixa
        "caution" -> Paleta.cautela
        "clear" -> Paleta.sucesso
        else -> Paleta.tintaSuave
    }
    Box(modifier.size(COLUNA_DA_MARCA).clearAndSetSemantics {}, contentAlignment = Alignment.Center) {
        when {
            girando -> Girando(Paleta.tintaSuave, 14.dp)
            fase == "failed" -> Icone(Icones.interrogacao, cor, tamanho = 18.dp)
            tom == "high" -> Icone(Icones.pare, cor, tamanho = 18.dp)
            tom == "caution" -> Icone(Icones.alerta, cor, tamanho = 18.dp)
            tom == "clear" -> Icone(Icones.vistoCheio, cor, tamanho = 18.dp)
            else -> Icone(Icones.iSolto, cor, tamanho = 18.dp)
        }
    }
}

/**
 * Um achado (o `FindingRow` do iOS): um traco curto de 6 x 1,5 dp na coluna da marca, na cor do nivel, na altura do meio das
 * minusculas da primeira linha, e o texto alinhado com o veredito, com o peso e o brilho do nivel. O traco e desenhado, fora do que o
 * leitor de tela diz.
 */
@Composable
private fun LinhaDoAchado(linha: JSONObject, semColuna: Boolean = false) {
    val tom = linha.optString("tone")
    val traco = when (tom) {
        "high" -> Paleta.baixa
        "caution" -> Paleta.cautela
        else -> Paleta.tintaApagada
    }
    val estiloDoTexto = estilo(Tipo.corpo).copy(fontWeight = if (tom == "high") FontWeight.SemiBold else FontWeight.Normal)
    val meioDasMinusculas = with(LocalDensity.current) { (estiloDoTexto.fontSize * 0.27f).toPx().toInt() }
    Row(Modifier.fillMaxWidth().clearAndSetSemantics { contentDescription = linha.optString("spoken", linha.optString("text")) },
        horizontalArrangement = Arrangement.spacedBy(Espaco.xs)) {
        // No cartao informativo, sem marca: o achado alinhado com o titulo, sem a coluna.
        if (!semColuna) {
            Box(Modifier.width(COLUNA_DA_MARCA).alignBy { it.measuredHeight / 2 + meioDasMinusculas }, contentAlignment = Alignment.Center) {
                Box(Modifier.size(width = 6.dp, height = 1.5.dp).clip(CircleShape).background(traco))
            }
        }
        Text(linha.optString("text"), style = estiloDoTexto, color = if (tom == "neutral" || tom == "clear") Paleta.tintaSuave else Paleta.tinta,
             modifier = Modifier.weight(1f).alignByBaseline())
    }
}

/**
 * O teste de compra e venda que rodou (o `SaleTestPanel` do iOS; venda nao testada nao aparece, pedido do dono de 14/12/2026), sem painel: o titulo em peso de linha, rotulo e valor sem cor nem peso, e a
 * ressalva em semibold. Alinhado com o texto do veredito.
 */
@Composable
private fun PainelDoTeste(teste: JSONObject, modifier: Modifier = Modifier) {
    fun texto(chave: String) = teste.optString(chave).takeIf { teste.has(chave) && !teste.isNull(chave) && it.isNotEmpty() }
    val linhas = teste.optJSONArray("rows").objetos().map { it.optString("label") to it.optString("value") }
    val ressalva = texto("caveatLead")
    Column(modifier.fillMaxWidth()) {
        Text(teste.optString("title"), style = estilo(Tipo.linha), color = Paleta.tinta)
        texto("detail")?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.padding(top = 2.dp)) }
        if (linhas.isNotEmpty()) LinhasDeRotuloEValor(linhas, Modifier.padding(top = Espaco.sm))
        if (ressalva != null) {
            Text(
                buildAnnotatedString {
                    withStyle(SpanStyle(fontWeight = FontWeight.SemiBold)) { append(ressalva) }
                    append(" ")
                    append(texto("caveat") ?: "")
                },
                style = estilo(Tipo.nota), color = Paleta.tinta, modifier = Modifier.padding(top = Espaco.sm),
            )
        }
        teste.optJSONArray("lines").textos().forEachIndexed { indice, linha ->
            val acima = if (indice > 0) Espaco.xs else if (linhas.isEmpty() && ressalva == null) 2.dp else Espaco.sm
            Text(linha, style = estilo(Tipo.nota), color = Paleta.tinta, modifier = Modifier.padding(top = acima))
        }
    }
}

/** O aviso recolhido numa linha, que abre o porque num toque (o `ExpandableCaution` do iOS). */
@Composable
fun CautelaQueAbre(titulo: String, mensagem: String, modifier: Modifier = Modifier) {
    var aberta by remember { mutableStateOf(false) }
    val giro by animateFloatAsState(if (aberta) 180f else 0f, label = "seta")
    val forma = RoundedCornerShape(Raio.cartao)
    Column(
        modifier.fillMaxWidth().clip(forma).background(Paleta.cautelaFundo).clickable(role = Role.Button) { aberta = !aberta }
            .padding(Espaco.sm).animateContentSize(),
        verticalArrangement = Arrangement.spacedBy(Espaco.xs),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.xs)) {
            Icone(Icones.alerta, Paleta.cautela, tamanho = 14.dp)
            Text(titulo, style = estilo(Tipo.nota).copy(fontWeight = FontWeight.SemiBold), color = Paleta.tinta, modifier = Modifier.weight(1f))
            Icone(Icones.abaixo, Paleta.tintaSuave, tamanho = 12.dp, modifier = Modifier.rotate(giro))
        }
        if (aberta) Text(mensagem, style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.padding(start = 22.dp))
    }
}

/**
 * Tocar num token de "Outros tokens" ou dos suspeitos (o `OtherTokenDetailView` do iOS): o contrato inteiro e o aviso de que
 * qualquer um cria token com qualquer nome. Sem enviar daqui (o caminho para enviar e adicionar como moeda custom, que le o token
 * de novo na rede). Trocar, sim, nas redes EVM e na Solana, se nao for suspeito: o motor confere as casas e simula antes de assinar.
 */
@Composable
fun DetalheDoOutroToken(id: String) {
    val escopo = rememberCoroutineScope()
    val retrato = Saldos.retrato
    // Salvo como moeda custom, o token sai de "Outros tokens": a pagina fica com o ultimo retrato dele enquanto fecha.
    var ultimo by remember(id) { mutableStateOf<Outro?>(null) }
    val achado = (retrato.todosOsOutros + retrato.outros + retrato.suspeitos).firstOrNull { it.id == id }
    LaunchedEffect(achado) { if (achado != null) ultimo = achado }
    val outro = achado ?: ultimo
    var detalhe by remember(id) { mutableStateOf<JSONObject?>(null) }
    // Lido de novo a cada retrato: o "pode adicionar" vem das moedas custom de agora, e nao das de quando a pagina abriu.
    LaunchedEffect(id, retrato) { detalhe = runCatching { Api.objeto("tokens.detalhe", JSONObject().put("id", id)) }.getOrNull() }
    var podeTrocar by remember(id) { mutableStateOf(false) }
    LaunchedEffect(id) {
        podeTrocar = outro?.suspeito == false && App.estado.carteira?.observacao != true && ControleDaTroca.permite(listOf(id))
    }
    if (outro == null) {
        TelaComBarra(aoVoltar = { Navegacao.fechar() }) {}
        return
    }
    val oculto = App.ocultarSaldos
    val moeda = App.estado.moeda
    val token = detalhe?.optJSONObject("token")
    TelaComBarra(aoVoltar = { Navegacao.fechar() }) { espaco ->
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(espaco).padding(top = Espaco.sm, bottom = Espaco.xl)) {
            Row(Modifier.padding(horizontal = Espaco.margem), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                LogoDaMoeda(outro.logoConfirmada, outro.simbolo, 48.dp, anel = Paleta.vazio, naoConferido = true,
                            logoConfirmada = outro.logoConfirmada != null, rede = outro.rede, redeCoingecko = Redes.rede(outro.rede)?.coingecko,
                            ativoDaLogo = outro.id)
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        Text(outro.simbolo, style = estilo(Tipo.titulo), color = Paleta.tinta, maxLines = 1, overflow = TextOverflow.Ellipsis,
                             modifier = Modifier.weight(1f, fill = false))
                        SeloDeToken(if (outro.suspeito) TipoDeSelo.suspeito else TipoDeSelo.naoVerificado)
                    }
                    Text(outro.nome, style = estilo(Tipo.nota), color = Paleta.tintaSuave, maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
            }

            Column(Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.lg), verticalArrangement = Arrangement.spacedBy(Espaco.xxs)) {
                Text(t("Nesta carteira"), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                Text(if (oculto) "••••" else Formato.cripto(outro.quantidade, outro.casas, outro.simbolo, Formato.EstiloCripto.cheio),
                     style = estilo(Tipo.numero), color = Paleta.tinta, maxLines = 1, overflow = TextOverflow.Ellipsis)
                val preco = outro.preco
                val valor = outro.valor
                val linhaDoPreco = when {
                    outro.suspeito -> t("Sem preço: token suspeito nunca entra no saldo total.")
                    preco == null || valor == null -> t("Sem preço confiável por contrato. Fica fora do saldo total.")
                    // O que so chegou: o preco vem de uma fonte so e nao entra no total (C1).
                    outro.foraDoTotal -> "≈ " + t("%@ pelo preço do contrato, %@ cada.", Formato.valor(valor, moeda), Formato.preco(preco, moeda)) +
                        " " + t("Estimativa de uma fonte só, fora do saldo total.")
                    else -> t("%@ pelo preço do contrato, %@ cada.", Formato.valor(valor, moeda), Formato.preco(preco, moeda))
                }
                Text(linhaDoPreco, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
            }

            // O grafico pelo contrato: CoinGecko, ou a pool de DEX com mais liquidez no GeckoTerminal. Token suspeito nunca ganha
            // grafico: um grafico bonito daria cara de confiavel a um golpe.
            if (!outro.suspeito) {
                Box(Modifier.padding(top = Espaco.lg)) {
                    // Com o contrato confirmado pela lista embarcada, o grafico e o preco pelo id da moeda; sem ele, pelo contrato.
                    SecaoDoGrafico(outro.idDoCatalogo, outro.preco, outro.variacao24h, moeda, precoGrande = false,
                                   contrato = if (outro.idDoCatalogo == null) id else null)
                }
                AvisoDoContrato(id, Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.md))
            }

            Faixa(TipoDeFaixa.cautela, if (outro.suspeito) t("Este token tem cara de golpe") else t("Token não verificado"),
                  Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.lg), mensagem = qualquerUmCriaToken)

            val motivos = token?.optJSONArray("motivos").textos()
            if (outro.suspeito && motivos.isNotEmpty()) {
                Column(Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.lg), verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                    Text(t("Por que está em suspeitos"), style = estilo(Tipo.cabecalho), color = Paleta.tinta)
                    for (motivo in motivos) PontoDoToken(textoDoMotivo(motivo), Icones.alertaContorno, Paleta.cautela)
                }
            }

            // Primeiro o contrato, depois o que ele faz, colados. A marca de golpe da fonte (o motivo `flaggedBySource`) o nucleo ja
            // sabe pelo id.
            token?.let { PainelDoContrato(it, Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.lg)) }
            LeituraDoContrato(id, Modifier.padding(horizontal = Espaco.margem).padding(top = if (token != null) Espaco.sm else Espaco.lg))

            if (podeTrocar) {
                BotaoPrimario(t("Trocar %@", outro.simbolo), Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.lg)) {
                    escopo.launch {
                        if (!ControleDaTroca.preparar(id, vende = true)) return@launch
                        Navegacao.fecharTudo()
                        Navegacao.aba = Aba.trocar
                    }
                }
            }

            if (token != null && detalhe?.optBoolean("podeAdicionar") == true) {
                Column(Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.lg), verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                    Text(t("Se você conhece este token e confere o contrato com a fonte oficial dele, pode adicioná-lo como moeda custom. A carteira lê o token de novo na rede antes de salvar."),
                         style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                    BotaoSecundario(t("Adicionar como moeda custom"), Modifier.fillMaxWidth()) {
                        val codigo = token.optString("codigo").takeIf { it.isNotEmpty() && it != "null" }
                        val referencia = token.optString("referencia")
                        Navegacao.folha {
                            // Salva, a folha e esta pagina saem juntas: a moeda agora mora na Carteira, com o aviso de adicionada.
                            // "Nao adicionar", voltar ou um erro ao salvar: a pagina fica.
                            AdicionarMoedaCustom(inicial = referencia, rede = token.optString("rede"), codigoInicial = codigo,
                                                 aoAdicionar = { Navegacao.fechar(); Navegacao.fechar() }) { Navegacao.fechar() }
                        }
                    }
                }
            }
        }
    }
}
