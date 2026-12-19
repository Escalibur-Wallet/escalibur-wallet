package app.escalibur.wallet.ui.enviar

import app.escalibur.wallet.ui.trocar.EntradaDeNumero
import app.escalibur.wallet.ui.trocar.MilharNaTela
import app.escalibur.wallet.ui.comp.MoedaQueVira
import app.escalibur.wallet.ui.comp.DestinoDoEnvio
import app.escalibur.wallet.ui.comp.IndicadorDaTroca
import app.escalibur.wallet.ui.trocar.RevisaoDoCancelamento
import app.escalibur.wallet.ui.trocar.LinhaDaOrdemQueCancela
import app.escalibur.wallet.ui.trocar.Folha
import app.escalibur.wallet.ui.comp.PlacaLaqueada
import app.escalibur.wallet.ui.carteira.Saldos
import app.escalibur.wallet.ui.carteira.TipoDeSelo
import app.escalibur.wallet.ui.comp.Girando
import android.content.ClipboardManager
import android.content.Intent
import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import app.escalibur.wallet.ui.comp.acimaDoTeclado
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.contextmenu.data.TextContextMenuKeys
import androidx.compose.foundation.text.contextmenu.modifier.filterTextContextMenuComponents
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Outline
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalTextToolbar
import androidx.compose.ui.platform.TextToolbar
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.nucleo.Eventos
import app.escalibur.wallet.nucleo.FalhaDoNucleo
import app.escalibur.wallet.ui.App
import app.escalibur.wallet.ui.Autorizacao
import app.escalibur.wallet.ui.Formato
import app.escalibur.wallet.ui.carteira.SeloDeToken
import app.escalibur.wallet.ui.carteira.LeituraDoDestino
import app.escalibur.wallet.ui.comp.LinhasDeRotuloEValor
import app.escalibur.wallet.ui.comp.Aceite
import app.escalibur.wallet.ui.comp.BotaoPrimario
import app.escalibur.wallet.ui.comp.BotaoSecundario
import app.escalibur.wallet.ui.comp.BotaoTerciario
import app.escalibur.wallet.ui.comp.CabecalhoDeFolha
import app.escalibur.wallet.ui.comp.Confirmacao
import app.escalibur.wallet.ui.comp.EnderecoEmBlocos
import app.escalibur.wallet.ui.comp.Faixa
import app.escalibur.wallet.ui.comp.Icone
import app.escalibur.wallet.ui.comp.Icones
import app.escalibur.wallet.ui.comp.Interruptor
import app.escalibur.wallet.ui.comp.LogoDaMoeda
import app.escalibur.wallet.ui.comp.SeloDaRede
import app.escalibur.wallet.ui.comp.TipoDeFaixa
import app.escalibur.wallet.ui.objetos
import app.escalibur.wallet.ui.principal.Navegacao
import app.escalibur.wallet.ui.receber.CampoDeBusca
import app.escalibur.wallet.ui.receber.ehContrato
import app.escalibur.wallet.ui.receber.lembrarBuscaPorContrato
import app.escalibur.wallet.ui.receber.linhasDoContrato
import app.escalibur.wallet.ui.receber.FluxoDeReceber
import app.escalibur.wallet.ui.receber.opcional
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Altura
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Raio
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import kotlinx.coroutines.delay
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.input.OffsetMapping
import androidx.compose.ui.text.input.TransformedText
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.runtime.key
import app.escalibur.wallet.ui.comp.DeslizeParaSeguir
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.NonCancellable
import org.json.JSONObject
import java.math.BigInteger
import java.util.Date

/** Uma linha da escolha: um ativo numa rede, porque todo envio acontece numa rede. */
private class AtivoParaEnviar(j: JSONObject) {
    val id: String = j.getString("id")
    val simbolo: String = j.getString("simbolo")
    val rede: String = j.getString("rede")
    val redeNome: String = j.getString("redeNome")
    val redeCoingecko: String = j.getString("redeCoingecko")
    val coingecko: String? = j.opcional("coingecko")
    val casas: Int = j.getInt("casas")
    val custom: Boolean = j.getBoolean("custom")
    /** A moeda custom imita uma protegida: o selo vira "Suspeito" (C3). */
    val imita: Boolean = j.optBoolean("imita")
    val conferido: Boolean = j.getBoolean("conferido")
    val disponivel: String = j.getString("disponivel")
    val valor: Double? = if (j.has("valor")) j.getDouble("valor") else null
    val indisponivel: String? = j.opcional("indisponivel")
}

/** Enviar, em tela cheia: a escolha do ativo e as etapas. Transmitindo, nao fecha. */
@Composable
fun FluxoDeEnviar(ativo: String?) {
    val controle = remember { ControleDoEnvio() }
    var escolhido by remember { mutableStateOf(ativo) }
    var recusa by remember { mutableStateOf<Pair<String, String>?>(null) }
    DisposableEffect(Unit) { onDispose { controle.encerrar() } }
    LaunchedEffect(Unit) {
        Eventos.eventos.filter { it.nome == "envio" }.collect { evento -> runCatching { controle.aplicar(JSONObject(evento.json)) } }
    }
    LaunchedEffect(escolhido) {
        val id = escolhido ?: return@LaunchedEffect
        val falha = controle.iniciar(id) ?: return@LaunchedEffect
        val motivo = falha.codigo.removePrefix("envio.indisponivel:")
        recusa = t("Envio indisponível") to
            if (motivo != falha.codigo) motivo else t("O saldo deste ativo ainda não foi lido. Atualize a carteira e tente de novo.")
        if (ativo != null) Navegacao.fechar() else escolhido = null
    }
    Column(Modifier.fillMaxSize().background(Paleta.vazio).statusBarsPadding().navigationBarsPadding().acimaDoTeclado()) {
        val retrato = controle.retrato
        when {
            escolhido == null -> EscolhaDoAtivo(aoBloquear = { simbolo, motivo -> recusa = t("Envio de %@ indisponível", simbolo) to motivo }) { escolhido = it }
            retrato == null -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                Girando(Paleta.tintaSuave, 20.dp)
            }
            else -> Etapas(controle, retrato, voltarParaEscolha = if (ativo == null) ({ controle.encerrar(); escolhido = null }) else null)
        }
    }
    recusa?.let { (titulo, mensagem) ->
        Confirmacao(titulo, mensagem, t("Entendi"), aoConfirmar = { recusa = null }, aoCancelar = { recusa = null }, destrutiva = false, soUmBotao = true)
    }
}

// MARK: E1 Escolha

@Composable
private fun ColumnScope.EscolhaDoAtivo(aoBloquear: (String, String) -> Unit, aoEscolher: (String) -> Unit) {
    var ativos by remember { mutableStateOf<List<AtivoParaEnviar>?>(null) }
    var busca by remember { mutableStateOf("") }
    val unidade = App.estado.moeda
    // O retrato de agora, sem ler a rede: a leitura em curso (da Carteira) segue e cada saldo que chega atualiza a lista, como
    // no iOS. Antes a lista saia uma vez so, do que ja estava guardado.
    LaunchedEffect(Unit) { Saldos.mostrar() }
    val retrato = Saldos.retrato
    LaunchedEffect(retrato) {
        ativos = runCatching { Api.lista("envio.ativos").objetos().map(::AtivoParaEnviar) }.getOrDefault(emptyList())
    }
    CabecalhoDeFolha("", { Navegacao.fechar() })
    val lista = ativos ?: return
    // So os saldos seguram a tela: as cotacoes e o reconhecimento chegam depois, sem mudar o que ha para enviar. Com algum
    // saldo ainda lendo ou repetindo, nunca "nada para enviar" (09/12/2026, o mesmo do iOS).
    if (lista.isEmpty() && retrato.lendoSaldos) {
        Text(t("Escolha o que enviar"), style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(horizontal = Espaco.margem))
        Row(Modifier.padding(Espaco.margem), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
            Girando(Paleta.tintaSuave, 20.dp)
            Text(t("Lendo os saldos desta carteira."), style = estilo(Tipo.corpo), color = Paleta.tintaSuave)
        }
        return
    }
    if (lista.isEmpty()) {
        // Como no iOS: a ilustracao logo abaixo do fechar, o texto embaixo dela e o Receber no rodape.
        Column(Modifier.weight(1f).fillMaxWidth().padding(horizontal = Espaco.margem).padding(top = Espaco.md, bottom = Espaco.xs),
               horizontalAlignment = Alignment.CenterHorizontally) {
            ArteDoEnvioVazio(280.dp, Modifier.padding(top = Espaco.sm))
            Text(t("Ainda não há ativos para enviar"), style = estilo(Tipo.titulo), color = Paleta.tinta, textAlign = TextAlign.Center,
                 modifier = Modifier.padding(top = Espaco.md))
            Text(t("Quando chegar saldo nesta carteira, ele aparece aqui para você escolher o que enviar."), style = estilo(Tipo.corpo),
                 color = Paleta.tintaSuave, textAlign = TextAlign.Center, modifier = Modifier.padding(top = Espaco.sm))
            Spacer(Modifier.weight(1f).heightIn(min = Espaco.md))
            // O Receber abre por cima do Enviar, como no iOS: fechando, volta para ca.
            BotaoPrimario(t("Receber")) { Navegacao.folha { FluxoDeReceber() } }
        }
        return
    }
    val termo = busca.trim()
    val filtrados = if (termo.isEmpty()) lista else lista.filter { it.simbolo.contains(termo, true) }
    // O contrato colado (pedido do dono, 14/12/2026): so os saldos com esse contrato (a lista verificada e as custom); o token que
    // a carteira tem fora da lista e o contrato que nada aqui conhece abrem o Adicionar moeda, e so depois enviam.
    val porContrato = lembrarBuscaPorContrato(termo, "enviar", versao = retrato)
    Text(t("Escolha o que enviar"), style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(horizontal = Espaco.margem))
    CampoDeBusca(busca, t("Buscar"), Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.md)) { busca = it }
    LazyColumn(Modifier.weight(1f).fillMaxWidth().padding(top = Espaco.xs)) {
        if (porContrato != null && porContrato.ehContrato(termo)) {
            linhasDoContrato(porContrato, anel = Paleta.vazio) { linha ->
                val item = linha.ativo?.let { ativo -> lista.firstOrNull { it.id == ativo.id } }
                when {
                    item != null -> item.indisponivel?.let { aoBloquear(item.simbolo, it) } ?: aoEscolher(item.id)
                    linha.tipo == "held" || linha.tipo == "unknown" -> Navegacao.folha {
                        app.escalibur.wallet.ui.carteira.AdicionarMoedaCustom(inicial = linha.contrato, rede = linha.rede) { Navegacao.fechar() }
                    }
                }
            }
            return@LazyColumn
        }
        items(filtrados, key = { it.id }) { item ->
            Row(
                Modifier.fillMaxWidth().clickable { item.indisponivel?.let { aoBloquear(item.simbolo, it) } ?: aoEscolher(item.id) }
                    .heightIn(min = Altura.linha).padding(horizontal = Espaco.margem),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
            ) {
                LogoDaMoeda(item.coingecko, item.simbolo, 40.dp, rede = item.rede, redeCoingecko = item.redeCoingecko, naoConferido = !item.conferido)
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                        Text(item.simbolo, style = estilo(Tipo.linha), color = Paleta.tinta)
                        if (item.custom) SeloDeToken(if (item.imita) TipoDeSelo.suspeito else TipoDeSelo.custom)
                    }
                    Text(
                        if (item.indisponivel == null) t("na %@ · %@", item.redeNome, Formato.cripto(item.disponivel, item.casas))
                        else t("na %@ · envio indisponível", item.redeNome),
                        style = estilo(Tipo.nota), color = Paleta.tintaSuave, maxLines = 1,
                    )
                }
                item.valor?.let { Text(Formato.valor(it, unidade), style = estilo(Tipo.nota), color = Paleta.tintaSuave) }
            }
        }
    }
}

// MARK: As etapas

@Composable
private fun ColumnScope.Etapas(controle: ControleDoEnvio, r: RetratoDoEnvio, voltarParaEscolha: (() -> Unit)?) {
    val escopo = rememberCoroutineScope()
    val enviando = r.etapa == "enviando"
    fun para(etapa: String) { escopo.launch { controle.chamar("envio.voltar", JSONObject().put("etapa", etapa)) } }
    val voltar: (() -> Unit)? = when (r.etapa) {
        "tag" -> ({ para("destino") })
        "valor" -> ({ para(if (r.precisaEtapaDaTag && r.tagDoEndereco == null) "tag" else "destino") })
        "revisao" -> ({ para("valor") })
        "destino" -> voltarParaEscolha
        else -> null
    }
    // Durante "Conferindo o historico da rede" o voltar fica parado, como no iOS (rodada 19 da revisao de seguranca).
    // Sempre ligado: desligado, o gesto caia no voltar da raiz, que fechava a tela no meio da transmissao; o envio saia da
    // memoria, o dono nao via "Enviado" e, sem resposta, perdia o "Transmitir de novo" (pentest de 07/12/2026). Transmitindo ou
    // com uma chamada da rede em andamento (a assinatura roda com `trabalhando`), o voltar nao faz nada.
    // B1 (caca de bugs de 09/12/2026): a espera da fila no Revisar ("Conferindo se a transacao anterior ja confirmou", ate 60 s)
    // nao prende a tela: o voltar e o X ficam ligados, como no iOS, e o nucleo para a espera quando a etapa muda ou o envio fecha.
    val ocupado = enviando || (controle.trabalhando && !r.conferindoFila)
    BackHandler(enabled = true) { if (!ocupado && !r.conferindoHistorico) voltar?.invoke() ?: Navegacao.fechar() }
    // Como no iOS: com etapa anterior (a tag, o valor, a revisao), o voltar a esquerda e o fechar a
    // direita (pedido do dono, 23/10/2026: o valor nao tinha como voltar ao endereco).
    CabecalhoDeFolha("", if (ocupado) null else ({ Navegacao.fechar() }),
                     aoVoltar = if (r.etapa in setOf("tag", "valor", "revisao") && !r.conferindoHistorico) voltar else null)
    Column(Modifier.weight(1f).fillMaxWidth().padding(horizontal = Espaco.margem).padding(top = Espaco.md, bottom = Espaco.xs)) {
        when (r.etapa) {
            "destino" -> EtapaDoDestino(controle, r)
            "tag" -> EtapaDaTag(controle, r)
            "valor" -> EtapaDoValor(controle, r)
            "revisao" -> EtapaDaRevisao(controle, r)
            "enviando", "enviado" -> EtapaDoStatus(controle, r)
            "incerto" -> EtapaIncerta(controle, r)
        }
    }
}

@Composable
private fun Cabecalho(r: RetratoDoEnvio) {
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
        LogoDaMoeda(r.coingecko, r.simbolo, 32.dp, rede = r.rede, redeCoingecko = r.redeCoingecko, naoConferido = !r.conferido)
        Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(t("Enviar %@", r.simbolo), style = estilo(Tipo.titulo), color = Paleta.tinta)
                if (r.custom) SeloDeToken(if (r.imita) TipoDeSelo.suspeito else TipoDeSelo.custom)
            }
            Text(t("pela rede %@", r.redeNome), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
        }
    }
}

// MARK: E2 Para

@Composable
private fun ColumnScope.EtapaDoDestino(controle: ControleDoEnvio, r: RetratoDoEnvio) {
    val escopo = rememberCoroutineScope()
    val contexto = LocalContext.current
    var texto by remember { mutableStateOf(r.textoDoDestino) }
    var envios by remember { mutableIntStateOf(0) }
    var carteiras by remember { mutableStateOf(false) }
    var tag by remember { mutableStateOf(r.tag) }
    var conferenciaDoParecido by remember(r.destino, r.rodadaDoDesafio) { mutableStateOf("") }
    var conferenciaDoOutroID by remember(r.destino, r.rodadaDoDesafio) { mutableStateOf("") }
    var conferenciaCega by remember(r.destino, r.rodadaDoDesafio) { mutableStateOf("") }
    /** O endereco entrou inteiro e o nucleo ainda nao respondeu: o campo fica escondido ate o retrato dizer se ha desafio, para o
     * nome colado nao aparecer nem por uma ida ao nucleo (revisao de seguranca, 09/11/2026). */
    var esperandoInteiro by remember { mutableStateOf(false) }

    // A ultima mudanca do destino manda: o campo segue o nucleo quando ele apaga o texto (a frase
    // colada por engano sai na hora) ou quando o link trouxe outro endereco.
    fun mudar(metodo: String, corpo: JSONObject, novo: String? = null) {
        if (novo != null) texto = novo
        val n = ++envios
        escopo.launch {
            controle.chamar(metodo, corpo)
            if (n == envios) {
                esperandoInteiro = false
                controle.retrato?.let { atual ->
                    if (atual.textoDoDestino != texto) texto = atual.textoDoDestino
                    tag = atual.tag
                }
            }
        }
    }
    fun conferir(campo: String, valor: Any) { escopo.launch { controle.chamar("envio.conferir", JSONObject().put(campo, valor)) } }

    // Para quem a carteira ja pagou nesta rede: sem a leitura, o Continuar espera.
    LaunchedEffect(r.rede) { controle.chamar("envio.historico") }

    Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(bottom = Espaco.lg)) {
        Cabecalho(r)
        Text(t("Para"), style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.lg))
        if (r.desafio || r.campoEscondido || esperandoInteiro) {
            CampoEscondido(Modifier.padding(top = Espaco.xs)) {
                conferenciaDoParecido = ""
                conferenciaDoOutroID = ""
                conferenciaCega = ""
                mudar("envio.editarDestino", JSONObject(), "")
            }
        } else {
            Box(
                Modifier.padding(top = Espaco.xs).fillMaxWidth().heightIn(min = Altura.campo)
                    .background(Paleta.corpo, RoundedCornerShape(Raio.cartao)).border(1.dp, Paleta.borda, RoundedCornerShape(Raio.cartao))
                    .padding(Espaco.md),
            ) {
                if (texto.isEmpty()) Text(t("Endereço"), style = estilo(Tipo.mono), color = Paleta.tintaMorta)
                BasicTextField(
                    texto, { novo ->
                        // Colado pelo menu do sistema ou pelo teclado: com um segredo, a area de transferencia esvazia tambem (o campo
                        // esvazia no nucleo), como no Colar do app (revisao de seguranca, 09/11/2026).
                        if (novo.length > texto.length + 1) {
                            val gerente = contexto.getSystemService(ClipboardManager::class.java)
                            escopo.launch { limparSeSegredo(gerente, novo, r.rede) }
                        }
                        if (entrouInteiro(texto, novo)) esperandoInteiro = true
                        mudar("envio.destino", JSONObject().put("texto", novo), novo)
                    },
                    textStyle = estilo(Tipo.mono).copy(color = Paleta.tinta), cursorBrush = SolidColor(Paleta.acento), maxLines = 3,
                    keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = KeyboardType.Ascii),
                    modifier = Modifier.fillMaxWidth(),
                )
            }
            Row(Modifier.padding(top = Espaco.xs), horizontalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                // O colar do iOS: so o texto, apagado quando nao ha nada para colar.
                val temTexto = remember { contexto.getSystemService(ClipboardManager::class.java).hasPrimaryClip() }
                Pilula(t("Colar"), null, ligado = temTexto) {
                    val gerente = contexto.getSystemService(ClipboardManager::class.java)
                    val colado = runCatching { gerente.primaryClip?.getItemAt(0)?.text?.toString() }.getOrNull().orEmpty()
                    if (colado.isNotEmpty()) {
                        // A frase ou a chave colada sai tambem da area de transferencia (como no iOS, revisao de seguranca, 09/11/2026).
                        escopo.launch { limparSeSegredo(gerente, colado, r.rede) }
                        mudar("envio.link", JSONObject().put("texto", colado))
                    }
                }
                Pilula(t("Ler QR"), Icones.qr) {
                    Navegacao.folha {
                        LeitorDeQR(aoFechar = { Navegacao.fechar() }) { lido ->
                            Navegacao.fechar()
                            mudar("envio.link", JSONObject().put("texto", lido))
                        }
                    }
                }
                if (r.variasCarteiras) Pilula(t("Minhas carteiras"), Icones.carteira) { carteiras = true }
            }
        }

        LinhaDaValidacao(r) { sugestao -> mudar("envio.trocarRede", JSONObject().put("ativo", sugestao)) }
        TagOpcional(r, tag) { novo ->
            tag = novo
            escopo.launch {
                controle.chamar("envio.conferir", JSONObject().put("tag", novo))
                // O campo fica com o que o nucleo guardou (o segredo apagado, o texto cortado em 120): o efeito abaixo nao roda na
                // segunda colagem do mesmo segredo, com o mesmo aviso.
                controle.retrato?.let { if (tag == novo && it.tag != novo) tag = it.tag }
            }
        }
        // O nucleo apagou a tag com um segredo: o campo segue.
        LaunchedEffect(r.avisoDaTag, r.tag) { if (r.avisoDaTag != null && r.tag.isEmpty()) tag = "" }

        val destino = r.destino
        val parecido = r.parecido
        if (parecido != null && destino != null) {
            // Parecido com nome da NEAR: o aviso e o do nome, e o desafio, o nome colado inteiro, a vista acima (revisao de
            // seguranca, 08/11/2026).
            val parecidoInteiro = parecido.trechoColado?.let { it.inicio == 0 && it.tamanho == destino.trim().length } == true
            Faixa(TipoDeFaixa.cautela, if (parecidoInteiro) t("Nome parecido com um que você já usou") else t("Endereço parecido com um que você já usou"),
                  Modifier.padding(top = Espaco.md),
                  mensagem = if (parecidoInteiro) t("Golpistas registram por centavos nomes assim, para o envio cair na conta deles.")
                             else t("As pontas são iguais, o meio é diferente. Golpistas mandam centavos de um endereço assim para ele aparecer no seu histórico."))
            Column(Modifier.padding(top = Espaco.sm), verticalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                // O nome colado escondido, como no desafio escondido: a vista, quem copiasse da tela passava (revisao de
                // seguranca, 09/11/2026). O conhecido fica a vista.
                EnderecoMarcado(t("Você colou"), destino, parecido.trechoColado, escondido = parecidoInteiro)
                EnderecoMarcado(parecido.rotulo, parecido.conhecido, parecido.trechoConhecido)
            }
            Text(if (parecidoInteiro) t("Para seguir, digite o nome inteiro da conta, com o final (como .near), lendo no lugar de onde você copiou o endereço.")
                 else t("Para seguir, digite os 6 caracteres marcados do endereço que você colou."), style = estilo(Tipo.nota), color = Paleta.tintaSuave,
                 modifier = Modifier.padding(top = Espaco.sm))
            if (parecido.caixaConta) NotaDaCaixa(Modifier.padding(top = Espaco.xxs))
            // Acima do campo: abaixo, o teclado e o Continuar o cobriam.
            if (r.nomeNaoConfere) NomeNaoConfere(Modifier.padding(top = Espaco.xs))
            CaixasDeConferencia(conferenciaDoParecido, parecido.trechoColado?.tamanho ?: 6, Modifier.padding(top = Espaco.sm), inteiro = parecidoInteiro) {
                conferenciaDoParecido = it
                conferir("parecido", it)
            }
        }

        val outro = r.outroID
        if (outro != null && destino != null) {
            Faixa(TipoDeFaixa.cautela, t("Mesma conta de um endereço que você já usou, com outro ID"), Modifier.padding(top = Espaco.md),
                  mensagem = t("Confira o ID com quem vai receber."))
            Column(Modifier.padding(top = Espaco.sm), verticalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                EnderecoMarcado(t("Você colou"), destino, outro.trechoColado, escondido = true)
                EnderecoMarcado(t("%@ · ID %@", outro.rotulo, outro.idConhecido), outro.conhecido, outro.trechoConhecido)
            }
            Text(t("Para seguir, digite o número do ID que quem vai receber mostra, ou os 6 últimos caracteres do endereço, lendo onde você o copiou."),
                 style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.sm))
            CampoCurto(conferenciaDoOutroID, t("Número do ID"), Modifier.padding(top = Espaco.xs), largura = 220.dp, semColar = true) {
                conferenciaDoOutroID = it
                conferir("outroID", it)
            }
        }

        val cego = r.cego
        if (cego != null) {
            // Na NEAR com nome, o trecho e o nome inteiro, com o registro (revisao de seguranca, 08/11/2026).
            val nomeInteiro = cego.trecho.inicio == 0 && cego.trecho.tamanho == cego.fonte.trim().length
            if (cego.todoEnvio) {
                Faixa(TipoDeFaixa.neutra, t("Conferência do endereço"), Modifier.padding(top = Espaco.md),
                      mensagem = if (nomeInteiro) t("Você pediu para conferir o endereço em todo envio. O nome da conta está escondido.")
                                 else t("Você pediu para conferir o endereço em todo envio. Os 6 últimos caracteres estão escondidos."), simples = true)
            } else {
                Faixa(TipoDeFaixa.neutra, t("Primeiro envio para este endereço"), Modifier.padding(top = Espaco.md),
                      mensagem = t("O histórico desta rede não pôde ser lido agora, então o app não consegue comparar com os endereços que você já usou. Confira o endereço com quem vai receber."))
            }
            EnderecoMarcado(t("Você colou"), cego.fonte, cego.trecho, escondido = true, modifier = Modifier.padding(top = Espaco.sm))
            Text(if (nomeInteiro) t("Para seguir, digite o nome inteiro da conta, com o final (como .near), lendo no lugar de onde você copiou o endereço.")
                 else t("Para seguir, digite os 6 últimos caracteres, lendo no lugar de onde você copiou o endereço."), style = estilo(Tipo.nota),
                 color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.sm))
            if (cego.caixaConta) NotaDaCaixa(Modifier.padding(top = Espaco.xxs))
            // Acima do campo: abaixo, o teclado e o Continuar o cobriam.
            if (r.nomeNaoConfere) NomeNaoConfere(Modifier.padding(top = Espaco.xs))
            CaixasDeConferencia(conferenciaCega, cego.trecho.tamanho, Modifier.padding(top = Espaco.sm), inteiro = nomeInteiro) {
                conferenciaCega = it
                conferir("cego", it)
            }
        }

        if (r.precisaConfirmarRede) {
            // Zera junto com o nucleo, que desliga a confirmacao a cada validacao (como o Toggle do iOS, ligado ao modelo).
            var confirmada by remember(r.destino, r.rodadaDoDesafio) { mutableStateOf(false) }
            Column(
                Modifier.padding(top = Espaco.md).fillMaxWidth().background(Paleta.corpo, RoundedCornerShape(Raio.cartao))
                    .border(1.dp, Paleta.borda, RoundedCornerShape(Raio.cartao)).padding(Espaco.md),
                verticalArrangement = Arrangement.spacedBy(Espaco.sm),
            ) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                    SeloDaRede(r.rede, r.redeCoingecko, 28.dp, Paleta.corpo)
                    Text(t("Envio pela rede %@", r.redeNome), style = estilo(Tipo.linha), color = Paleta.tinta)
                }
                r.notaDaRede?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave) }
                // Um interruptor verde, como no iOS.
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                    Text(r.textoDaConfirmacaoDeRede ?: "", style = estilo(Tipo.nota), color = Paleta.tinta, modifier = Modifier.weight(1f))
                    Interruptor(confirmada, {
                        confirmada = it
                        conferir("rede", it)
                    })
                }
            }
        }

        if (r.contatos.isNotEmpty()) {
            Text(t("Endereços salvos"), style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.lg))
            for (contato in r.contatos) {
                Row(
                    Modifier.fillMaxWidth().heightIn(min = Altura.linhaCompacta).clickable {
                        esperandoInteiro = true
                        mudar("envio.escolher", JSONObject().put("endereco", contato.endereco).put("tag", contato.tag ?: ""), contato.endereco)
                    },
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(contato.nome, style = estilo(Tipo.linha), color = Paleta.tinta, modifier = Modifier.weight(1f))
                    Text(Formato.endereco(contato.endereco), style = estilo(Tipo.monoPequeno), color = Paleta.tintaSuave)
                }
            }
        }
    }
    BotaoPrimario(
        t("Continuar"), ligado = r.podeTocarContinuar,
        carregando = controle.trabalhando || (r.destino != null && !r.historicoLido),
    ) { escopo.launch { controle.trabalhar("envio.continuar") } }

    if (carteiras) {
        FolhaDeCarteiras(r, aoFechar = { carteiras = false }) { carteira ->
            carteiras = false
            esperandoInteiro = true
            mudar("envio.escolher", JSONObject().put("endereco", carteira.endereco).put("tag", ""), carteira.endereco)
        }
    }
}

@Composable
private fun LinhaDaValidacao(r: RetratoDoEnvio, aoTrocarRede: (String) -> Unit) {
    val problema = r.problema
    val destino = r.destino
    if (problema != null) {
        Column(Modifier.padding(top = Espaco.sm), verticalArrangement = Arrangement.spacedBy(Espaco.sm)) {
            if (problema.isNotEmpty()) Text(problema, style = estilo(Tipo.nota), color = Paleta.baixa)
            r.sugestao?.let { (ativo, simbolo, rede) -> BotaoSecundario(t("Enviar %@ pela %@", simbolo, rede)) { aoTrocarRede(ativo) } }
        }
    } else if (destino != null) {
        Column(Modifier.padding(top = Espaco.sm), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            // O endereco como vai para a transacao, com as pontas marcadas para conferir contra a
            // origem. Com um desafio na tela, ele some com o campo: o trecho se leria aqui.
            if (!r.desafio && !r.campoEscondido) EnderecoEmBlocos(destino, Modifier.padding(bottom = Espaco.xxs))
            r.rotuloDoDestino?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.alta) }
            r.tagDoEndereco?.let { Text(t("A tag de destino %@ veio junto no endereço.", it), style = estilo(Tipo.nota), color = Paleta.tintaSuave) }
            if (r.primeiroEnvio) Text(t("Primeira vez que você envia para este endereço."), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
        }
    }
}

/** Tag, memo ou comentario quando a rede tem e o destino nao exige: o campo ja vem aberto. */
@Composable
private fun TagOpcional(r: RetratoDoEnvio, tag: String, aoMudar: (String) -> Unit) {
    if (r.muxed) {
        Text(t("Endereço M: o ID de quem recebe já vai dentro dele, sem memo."), style = estilo(Tipo.nota), color = Paleta.tintaSuave,
             modifier = Modifier.padding(top = Espaco.md))
        return
    }
    if (r.tipoDeTag == "none" || r.precisaEtapaDaTag) return
    val exchange = t("Exchanges pedem para saber de quem é o depósito. Se quem pediu o envio deu")
    val (titulo, explicacao) = when (r.tipoDeTag) {
        "stellarMemo" -> t("Memo (MEMO)") to t("%@ um memo, cole aqui exatamente igual. Para uma carteira pessoal, deixe vazio.", exchange)
        "tonComment" -> t("Comentário (Memo)") to t("%@ um comentário ou memo, cole aqui exatamente igual. Para uma carteira pessoal, deixe vazio.", exchange)
        else -> t("Tag de destino (Destination Tag)") to
            t("%@ uma tag (um número), cole aqui. Sem ela, a exchange pode não achar o depósito. Para uma carteira pessoal, deixe vazio.", exchange)
    }
    Column(Modifier.padding(top = Espaco.lg), verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(titulo, style = estilo(Tipo.linha), color = Paleta.tinta)
            Text(t("opcional"), style = estilo(Tipo.nota), color = Paleta.tintaApagada)
        }
        Text(explicacao, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
        CampoDaTag(tag, if (r.tipoDeTag == "xrplTag") "Ex.: 123456789" else t("Cole aqui, se tiver"), r.tipoDeTag == "xrplTag", Altura.campo, aoMudar)
        r.problemaDaTag?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.baixa) }
        r.avisoDaTag?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.baixa) }
        // A tag do destino de antes saiu quando o endereco mudou (como no iOS).
        r.tagApagada?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.cautela) }
        if (r.tagDoLink) Text(t("Veio do código que você leu. Confira com quem pediu."), style = estilo(Tipo.nota), color = Paleta.cautela)
    }
}

@Composable
private fun CampoDaTag(texto: String, dica: String, numerico: Boolean, altura: Dp, aoMudar: (String) -> Unit) {
    Box(
        Modifier.fillMaxWidth().height(altura).background(Paleta.corpo, RoundedCornerShape(Raio.cartao))
            .border(1.dp, Paleta.borda, RoundedCornerShape(Raio.cartao)).padding(horizontal = Espaco.md),
        contentAlignment = Alignment.CenterStart,
    ) {
        if (texto.isEmpty()) Text(dica, style = estilo(Tipo.mono), color = Paleta.tintaMorta)
        BasicTextField(
            // O colado vai inteiro ao nucleo, que confere e so depois corta em 120: cortado aqui, o par de 128 hexadecimais ou a
            // chave da Cardano passavam como pedaco (revisao de seguranca, 09/11/2026).
            texto, { aoMudar(it.take(4096)) }, singleLine = true,
            textStyle = estilo(Tipo.mono).copy(color = Paleta.tinta), cursorBrush = SolidColor(Paleta.acento),
            keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false,
                                              keyboardType = if (numerico) KeyboardType.Number else KeyboardType.Ascii),
            modifier = Modifier.fillMaxWidth(),
        )
    }
}

@Composable
private fun Pilula(titulo: String, icone: ImageVector?, ligado: Boolean = true, acao: () -> Unit) {
    Row(
        Modifier.height(34.dp).clip(CircleShape).background(Paleta.trilho).clickable(enabled = ligado, onClick = acao).padding(horizontal = Espaco.sm),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        if (icone != null) Icone(icone, Paleta.tinta, tamanho = 15.dp)
        Text(titulo, style = estilo(Tipo.rotulo), color = if (ligado) Paleta.tinta else Paleta.tintaApagada)
    }
}

/** O campo do endereco enquanto um desafio esta na tela: escondido, porque a resposta se leria nele. */
@Composable
fun CampoEscondido(modifier: Modifier = Modifier, aoEditar: () -> Unit) {
    Row(
        modifier.fillMaxWidth().heightIn(min = Altura.campo).background(Paleta.corpo, RoundedCornerShape(Raio.cartao))
            .border(1.dp, Paleta.borda, RoundedCornerShape(Raio.cartao)).padding(start = Espaco.md, end = Espaco.xs, top = Espaco.xs, bottom = Espaco.xs),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
    ) {
        Icone(Icones.olhoRiscado, Paleta.tintaSuave, tamanho = 16.dp)
        Text(t("Escondido enquanto você confere"), style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.weight(1f))
        Box(Modifier.height(34.dp).clip(CircleShape).background(Paleta.trilho).clickable(onClick = aoEditar).padding(horizontal = Espaco.sm),
            contentAlignment = Alignment.Center) {
            Text(t("Editar"), style = estilo(Tipo.rotulo), color = Paleta.tinta)
        }
    }
}

/** Um endereco com o trecho que o dono le e digita destacado; escondido, ele le na fonte. */
@Composable
fun EnderecoMarcado(rotulo: String, endereco: String, trecho: Trecho?, escondido: Boolean = false, modifier: Modifier = Modifier) {
    val texto = buildAnnotatedString {
        if (trecho == null || trecho.inicio < 0 || trecho.inicio + trecho.tamanho > endereco.length) {
            append(endereco)
        } else {
            append(endereco.substring(0, trecho.inicio))
            // O nome inteiro escondido vai em 8 pontos fixos: um por letra diria o tamanho do colado (revisao de seguranca, 08/11/2026).
            val inteiro = trecho.inicio == 0 && trecho.tamanho == endereco.length
            withStyle(SpanStyle(color = Paleta.cautela, textDecoration = TextDecoration.Underline)) {
                append(if (escondido) "•".repeat(if (inteiro) 8 else trecho.tamanho) else endereco.substring(trecho.inicio, trecho.inicio + trecho.tamanho))
            }
            append(endereco.substring(trecho.inicio + trecho.tamanho))
        }
    }
    Column(modifier, verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(rotulo, style = estilo(Tipo.nota), color = Paleta.tintaApagada)
        Text(texto, style = estilo(Tipo.mono), color = Paleta.tinta)
    }
}

/** O nome inteiro digitado nao conferiu no toque do Continuar ou do Salvar (o WholeNameMiss do iOS). */
@Composable
fun NomeNaoConfere(modifier: Modifier = Modifier) {
    Text(t("O nome não confere com o que você colou. Se você digitou o que está na fonte, o endereço colado foi trocado: apague e copie de novo."),
         style = estilo(Tipo.nota), color = Paleta.baixa, modifier = modifier)
}

/** Nas redes em que a caixa e parte do endereco, o desafio confere maiusculas e minusculas (`AddressPoisoning.caseMatters`). */
@Composable
fun NotaDaCaixa(modifier: Modifier = Modifier) {
    Text(t("Maiúsculas e minúsculas contam."), style = estilo(Tipo.nota), color = Paleta.tintaApagada, modifier = modifier)
}

/** Um campo curto. Com `semColar`, o de um desafio (o ID e o memo, lidos na fonte): um caractere por vez e sem Colar, como as
 * caixas (`CaixasDeConferencia`), ate 20, o maior ID (revisao de seguranca, 08/11/2026). */
@Composable
fun CampoCurto(texto: String, dica: String, modifier: Modifier = Modifier, largura: Dp = 180.dp, semColar: Boolean = false, aoMudar: (String) -> Unit) {
    Box(
        modifier.widthIn(max = largura).fillMaxWidth().height(Altura.campo).background(Paleta.corpo, RoundedCornerShape(Raio.chip))
            .padding(horizontal = Espaco.sm),
        contentAlignment = Alignment.CenterStart,
    ) {
        if (texto.isEmpty()) Text(dica, style = estilo(Tipo.mono), color = Paleta.tintaMorta)
        val teclado = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = KeyboardType.Ascii)
        if (semColar) {
            CampoSemColar(texto, 20, aoMudar, Modifier.fillMaxWidth(), estilo(Tipo.mono).copy(color = Paleta.tinta), SolidColor(Paleta.acento), teclado)
        } else {
            BasicTextField(
                texto, { aoMudar(it.take(32)) }, singleLine = true, textStyle = estilo(Tipo.mono).copy(color = Paleta.tinta),
                cursorBrush = SolidColor(Paleta.acento), keyboardOptions = teclado, modifier = Modifier.fillMaxWidth(),
            )
        }
    }
}

/**
 * Os caracteres da conferencia do endereco, um por caixa (pedido do dono, 27/10/2026): da para ver
 * quantos faltam e qual vem agora, marcado na cor de acao. O campo de verdade recebe o teclado e so
 * desenha as caixas; espaco nao entra, e o que passa do tamanho do trecho fica de fora.
 * O nome inteiro de uma conta NEAR (`inteiro`) nao cabe em caixas: um campo so, que aceita ate 64, para o nome verdadeiro mais
 * comprido nao parar no tamanho do colado e passar com o comeco; sem contagem, que diria o tamanho do colado.
 */
@Composable
fun CaixasDeConferencia(texto: String, quantos: Int, modifier: Modifier = Modifier, inteiro: Boolean = false, aoMudar: (String) -> Unit) {
    var focado by remember { mutableStateOf(false) }
    val forma = RoundedCornerShape(Raio.trilho)
    val estiloDaCaixa = estilo(Tipo.mono).copy(fontSize = 22.sp, fontWeight = FontWeight.SemiBold)
    val teclado = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = KeyboardType.Ascii)
    if (inteiro) {
        CampoSemColar(
            texto, 64, aoMudar,
            modifier.fillMaxWidth().height(56.dp).background(Paleta.controle, forma)
                .border(1.5.dp, if (focado) Paleta.acento else Paleta.bordaForte, forma)
                .onFocusChanged { focado = it.isFocused },
            estiloDaCaixa.copy(fontSize = 20.sp, color = Paleta.tinta), SolidColor(Paleta.acento), teclado,
        ) { campo -> Box(Modifier.padding(horizontal = Espaco.sm), contentAlignment = Alignment.CenterStart) { campo() } }
        return
    }
    CampoSemColar(texto, quantos, aoMudar, modifier.fillMaxWidth().onFocusChanged { focado = it.isFocused }, estiloDaCaixa,
                  SolidColor(Paleta.tinta), teclado) { _ ->
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(Espaco.xs, Alignment.CenterHorizontally)) {
            for (i in 0 until quantos) {
                val atual = focado && i == minOf(texto.length, quantos - 1)
                // Cada caixa com fundo e contorno a vista: no escuro sobre escuro elas sumiam (pedido do dono, 08/11/2026).
                Box(
                    Modifier.size(46.dp, 56.dp).background(Paleta.controle, forma).border(1.5.dp, if (atual) Paleta.acento else Paleta.bordaForte, forma),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(texto.getOrNull(i)?.toString() ?: "", style = estiloDaCaixa, color = Paleta.tinta)
                }
            }
        }
    }
}

/**
 * O campo de um desafio, lido na fonte e digitado: so entra um caractere por vez, contado na edicao de verdade, com a selecao
 * de antes, e o Colar sai do menu (o antigo e o novo do Compose). Colar a area de transferencia, que um programa no computador
 * pode ter trocado, dava a resposta certa no nome inteiro de uma conta NEAR, tambem por cima do texto selecionado; o chip da
 * area de transferencia do teclado entra de uma vez e fica de fora (revisao de seguranca, 08/11/2026). O `ChallengeTextField`
 * do iOS faz igual.
 */
@Composable
private fun CampoSemColar(
    texto: String, limite: Int, aoMudar: (String) -> Unit, modifier: Modifier, estiloDoTexto: TextStyle, cursor: Brush,
    teclado: KeyboardOptions, moldura: @Composable (campo: @Composable () -> Unit) -> Unit = { it() },
) {
    var valor by remember { mutableStateOf(TextFieldValue(texto, TextRange(texto.length))) }
    // O texto pode mudar por fora (o Editar do destino zera): a selecao volta para o fim.
    val atual = if (valor.text == texto) valor else TextFieldValue(texto, TextRange(texto.length))
    val barra = LocalTextToolbar.current
    val semColar = remember(barra) { BarraSemColar(barra) }
    CompositionLocalProvider(LocalTextToolbar provides semColar) {
        BasicTextField(
            atual,
            { novo ->
                when {
                    novo.text == atual.text -> valor = novo
                    novo.text.length <= limite && umaTecla(atual, novo.text) -> { valor = novo; aoMudar(novo.text) }
                }
            },
            modifier = modifier.filterTextContextMenuComponents { it.key != TextContextMenuKeys.PasteKey },
            singleLine = true, textStyle = estiloDoTexto, cursorBrush = cursor, keyboardOptions = teclado, decorationBox = moldura,
        )
    }
}

/**
 * A mudanca de `velho` para `novo` e uma tecla: um caractere sem espaco no cursor ou no lugar da selecao, ou apagar (a selecao,
 * ou caracteres colados ao cursor). Colar, por cima da selecao ou nao, e qualquer troca de mais de um caractere nao sao.
 */
internal fun umaTecla(velho: TextFieldValue, novo: String): Boolean {
    if (novo.any(Char::isWhitespace)) return false
    val texto = velho.text
    val a = velho.selection.min.coerceIn(0, texto.length)
    val b = velho.selection.max.coerceIn(0, texto.length)
    val antes = texto.substring(0, a)
    val depois = texto.substring(b)
    if (novo.length == antes.length + 1 + depois.length && novo.startsWith(antes) && novo.endsWith(depois)) return true
    if (a != b) return novo == antes + depois
    val k = texto.length - novo.length
    return k > 0 && ((a >= k && novo == texto.substring(0, a - k) + depois) || (a + k <= texto.length && novo == antes + texto.substring(a + k)))
}

/**
 * O endereco entrou inteiro de uma vez (o `AddressPoisoning.enteredWhole` do nucleo): o que entrou, medido pelo comeco e pelo
 * fim em comum, tem mais de um caractere e ponto, ou o resultado termina no registro ou tem 32 ou mais. Deslizar no teclado poe
 * uma palavra sem ponto, tambem depois de um ponto.
 */
internal fun entrouInteiro(antes: String, depois: String): Boolean {
    val comeco = antes.commonPrefixWith(depois).length
    val fim = antes.substring(comeco).commonSuffixWith(depois.substring(comeco)).length
    val inserido = depois.substring(comeco, depois.length - fim)
    // Trocar caracteres (colar por cima de um nome parecido) e entrada inteira: deslizar no teclado so acrescenta.
    val removido = antes.length - comeco - fim
    // So quando o resultado pode ser conta que o golpista registra: a sugestao do teclado que troca uma palavra nao arma. Um
    // caractere trocado por outro (colar por cima com uma letra de diferenca) conta; os 32 sao do que entrou.
    val registravel = '.' in depois || depois.length >= 32
    if (inserido.length <= 1 && !(removido > 0 && inserido.isNotEmpty())) return false
    return '.' in inserido || (removido > 0 && registravel) || depois.endsWith(".near") || depois.endsWith(".tg") || inserido.length >= 32
}

/** O Colar do app trouxe uma frase ou uma chave: a area de transferencia esvazia, para a copia nao seguir no historico do teclado
 * (revisao de seguranca, 09/11/2026). */
suspend fun limparSeSegredo(gerente: android.content.ClipboardManager, texto: String, rede: String?) {
    // Com a rede da tela (a chave com 0x na EVM), e na falha do nucleo esvazia tambem.
    val corpo = JSONObject().put("texto", texto).apply { if (rede != null) put("rede", rede) }
    val segredo = runCatching { Api.objeto("texto.segredo", corpo).optBoolean("segredo") }.getOrDefault(true)
    if (segredo) runCatching { gerente.clearPrimaryClip() }
}

/** A barra de texto antiga do Compose, sem o Colar. */
private class BarraSemColar(private val base: TextToolbar) : TextToolbar by base {
    override fun showMenu(
        rect: Rect, onCopyRequested: (() -> Unit)?, onPasteRequested: (() -> Unit)?, onCutRequested: (() -> Unit)?,
        onSelectAllRequested: (() -> Unit)?,
    ) = base.showMenu(rect, onCopyRequested, null, onCutRequested, onSelectAllRequested)

    override fun showMenu(
        rect: Rect, onCopyRequested: (() -> Unit)?, onPasteRequested: (() -> Unit)?, onCutRequested: (() -> Unit)?,
        onSelectAllRequested: (() -> Unit)?, onAutofillRequested: (() -> Unit)?,
    ) = base.showMenu(rect, onCopyRequested, null, onCutRequested, onSelectAllRequested, onAutofillRequested)
}

/** As outras carteiras deste app com conta nesta rede: o endereco vem da propria carteira. */
@Composable
private fun FolhaDeCarteiras(r: RetratoDoEnvio, aoFechar: () -> Unit, aoEscolher: (RetratoDoEnvio.MinhaCarteira) -> Unit) {
    Dialog(onDismissRequest = aoFechar, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        app.escalibur.wallet.ui.comp.ProtegerJanela()
        Column(Modifier.fillMaxSize().background(Paleta.vazio).statusBarsPadding().navigationBarsPadding()) {
            CabecalhoDeFolha(t("Minhas carteiras"), aoFechar)
            Column(Modifier.verticalScroll(rememberScrollState()).padding(horizontal = Espaco.margem).padding(top = Espaco.md),
                   verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                if (r.minhasCarteiras.isEmpty() && r.carteirasBarradas.isEmpty()) {
                    Text(if (r.rede == "xrpl") t("Nenhuma outra carteira deste app tem conta no %@.", r.redeNome)
                         else t("Nenhuma outra carteira deste app tem conta na %@.", r.redeNome),
                         style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                }
                for (carteira in r.minhasCarteiras) {
                    Row(
                        Modifier.fillMaxWidth().clip(RoundedCornerShape(Raio.cartao)).background(Paleta.corpo).clickable { aoEscolher(carteira) }.padding(Espaco.sm),
                        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
                    ) {
                        Box(Modifier.size(36.dp).clip(CircleShape).background(Paleta.trilho), contentAlignment = Alignment.Center) {
                            Icone(Icones.carteira, Paleta.tintaSuave, tamanho = 17.dp)
                        }
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(carteira.nome, style = estilo(Tipo.linha), color = Paleta.tinta)
                            Text(Formato.endereco(carteira.endereco), style = estilo(Tipo.monoPequeno), color = Paleta.tintaSuave)
                            // Entre a carteira de sempre e a com passphrase, o aviso antes de escolher.
                            if (carteira.liga) Text(t("Quem tiver só as palavras vê este envio e o saldo da carteira com passphrase, sem poder movê-lo."),
                                                    style = estilo(Tipo.nota), color = Paleta.cautela, modifier = Modifier.padding(top = 2.dp))
                        }
                        Icone(Icones.avancar, Paleta.tintaApagada, tamanho = 13.dp)
                    }
                }
                // As que nao podem receber por aqui: apagadas, sem toque, com o motivo embaixo (como no iOS).
                for (barrada in r.carteirasBarradas) {
                    Row(
                        Modifier.fillMaxWidth().clip(RoundedCornerShape(Raio.cartao)).background(Paleta.corpo.copy(alpha = 0.5f)).padding(Espaco.sm),
                        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
                    ) {
                        Box(Modifier.size(36.dp).clip(CircleShape).background(Paleta.trilho), contentAlignment = Alignment.Center) {
                            Icone(Icones.carteira, Paleta.tintaApagada, tamanho = 17.dp)
                        }
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(barrada.nome, style = estilo(Tipo.linha), color = Paleta.tintaApagada)
                            Text(barrada.motivo, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                        }
                    }
                }
            }
        }
    }
}

// MARK: E3 Tag

@Composable
private fun ColumnScope.EtapaDaTag(controle: ControleDoEnvio, r: RetratoDoEnvio) {
    val escopo = rememberCoroutineScope()
    var tag by remember { mutableStateOf(r.tag) }
    // O nucleo apagou a tag com um segredo: o campo segue.
    LaunchedEffect(r.avisoDaTag, r.tag) { if (r.avisoDaTag != null && r.tag.isEmpty()) tag = "" }
    val exige = r.exigeTag
    // As frases inteiras para cada tipo: o nome muda o genero e a ordem da frase em cada idioma.
    val (titulo, corpo, dica, pular) = when (r.tipoDeTag) {
        "stellarMemo" -> listOf(
            if (exige) t("Esta conta exige memo") else t("Este endereço é de uma exchange"),
            if (exige) t("A exchange usa o memo para saber que este envio é seu. Copie da tela de depósito da exchange, a mesma onde está o endereço.")
            else t("Exchanges quase sempre pedem memo. Sem ele, o valor chega na exchange mas não na sua conta, e recuperar leva semanas de suporte."),
            t("Memo"), t("A exchange não pediu memo"),
        )
        "tonComment" -> listOf(
            if (exige) t("Esta conta exige comentário") else t("Este endereço é de uma exchange"),
            if (exige) t("A exchange usa o comentário para saber que este envio é seu. Copie da tela de depósito da exchange, a mesma onde está o endereço.")
            else t("Exchanges quase sempre pedem comentário. Sem ele, o valor chega na exchange mas não na sua conta, e recuperar leva semanas de suporte."),
            t("Comentário"), t("A exchange não pediu comentário"),
        )
        else -> listOf(
            if (exige) t("Esta conta exige tag de destino") else t("Este endereço é de uma exchange"),
            if (exige) t("A exchange usa a tag de destino para saber que este envio é seu. Copie da tela de depósito da exchange, a mesma onde está o endereço.")
            else t("Exchanges quase sempre pedem tag de destino. Sem ela, o valor chega na exchange mas não na sua conta, e recuperar leva semanas de suporte."),
            t("Tag de destino"), t("A exchange não pediu tag de destino"),
        )
    }
    Text(titulo, style = estilo(Tipo.titulo), color = Paleta.tinta)
    Text(corpo, style = estilo(Tipo.corpo), color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.sm))
    Box(Modifier.padding(top = Espaco.lg)) {
        CampoDaTag(tag, dica, r.tipoDeTag == "xrplTag", 56.dp) { novo ->
            tag = novo
            escopo.launch {
                controle.chamar("envio.conferir", JSONObject().put("tag", novo))
                controle.retrato?.let { if (tag == novo && it.tag != novo) tag = it.tag }
            }
        }
    }
    r.problemaDaTag?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.baixa, modifier = Modifier.padding(top = Espaco.xs)) }
    r.avisoDaTag?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.baixa, modifier = Modifier.padding(top = Espaco.xs)) }
    r.tagApagada?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.cautela, modifier = Modifier.padding(top = Espaco.xs)) }
    Spacer(Modifier.weight(1f))
    BotaoPrimario(t("Continuar"), ligado = tag.isNotEmpty() && r.problemaDaTag == null) {
        escopo.launch { controle.chamar("envio.tag", JSONObject().put("texto", tag).put("pular", false)) }
    }
    if (!exige) {
        BotaoSecundario(pular, Modifier.padding(top = Espaco.sm)) {
            escopo.launch { controle.chamar("envio.tag", JSONObject().put("texto", "").put("pular", true)) }
        }
    }
}

// MARK: E4 Valor

@Composable
private fun ColumnScope.EtapaDoValor(controle: ControleDoEnvio, r: RetratoDoEnvio) {
    val escopo = rememberCoroutineScope()
    var valor by remember { mutableStateOf(r.valor) }
    val limite = runCatching { BigInteger(r.disponivel) }.getOrDefault(BigInteger.ZERO)
    val pedido: BigInteger? = if (r.tudo) limite else Formato.lerQuantidade(valor, r.casas)
    // Falta a moeda que paga a taxa: o disponivel e o saldo de verdade, e o campo, o Max e o deslizante ficam desligados (digitar
    // um valor que nao pode sair so confundia; pedido do dono, 07/12/2026, como no iOS).
    val falta = r.faltaDaTaxa
    val passou = falta == null && !r.tudo && pedido != null && pedido > limite
    // O que esta reservado em ordens de venda abertas deste ativo: o valor que passa do livre abre a folha de liberar.
    val reservado = r.ordens?.reservado ?: BigInteger.ZERO
    val livre = (limite - reservado).max(BigInteger.ZERO)
    val passaDoLivre = reservado.signum() > 0 && pedido != null && pedido > livre
    var mostrandoOrdens by remember { mutableStateOf(false) }
    val foco = remember { FocusRequester() }
    val teclado = LocalSoftwareKeyboardController.current
    val gerenteDeFoco = LocalFocusManager.current
    LaunchedEffect(Unit) {
        // Sem a moeda da taxa (ja lida numa passagem anterior), o teclado nao sobe: nao ha valor a digitar. E so com o campo
        // vazio, sem "Enviar tudo" e sem trabalho em curso (revisao final de 08/12/2026, a mesma regra do iOS): voltando da
        // revisao com o valor ja escolhido, o teclado nao sobe sozinho por cima dele.
        if (r.faltaDaTaxa == null && valor.isEmpty() && !r.tudo && !controle.trabalhando) runCatching { foco.requestFocus() }
        controle.chamar("envio.disponivel")
    }
    // A falta da taxa chegou com o teclado ja aberto: ele desce. Enquanto ela durar, o disponivel e lido de novo de tempos em
    // tempos: quando a moeda da taxa chega com a tela aberta, o aviso some sozinho.
    // So com o app na frente (na volta, uma leitura na hora), e mais devagar depois de 2 minutos: a tela esquecida aberta nao
    // fica perguntando o saldo a rede a cada 15 s (como no iOS).
    var naFrente by remember { mutableStateOf(true) }
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) { naFrente = true }
    LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) { naFrente = false }
    LaunchedEffect(falta != null, naFrente) {
        if (falta == null) return@LaunchedEffect
        gerenteDeFoco.clearFocus()
        teclado?.hide()
        if (!naFrente) return@LaunchedEffect
        val inicio = System.nanoTime()
        if (!controle.trabalhando) controle.chamar("envio.disponivel", JSONObject().put("manter", true))
        while (true) {
            delay(if (System.nanoTime() - inicio < 120_000_000_000L) 15_000 else 30_000)
            if (!controle.trabalhando) controle.chamar("envio.disponivel", JSONObject().put("manter", true))
        }
    }
    // O aviso da transacao anterior na tela: a conferencia segue sozinha e o aviso some quando a conta solta, sem o dono sair
    // e voltar (08/12/2026, o `watchQueue` do iOS). A cada 10 s nos dois primeiros minutos e a cada 30 s depois, os numeros
    // do `QueueWatchPace` do nucleo: a tela esquecida aberta nao fica perguntando a rede a cada 10 s.
    LaunchedEffect(r.filaBloqueada, naFrente) {
        if (!r.filaBloqueada || !naFrente) return@LaunchedEffect
        val inicioDaFila = System.nanoTime()
        while (true) {
            delay(if (System.nanoTime() - inicioDaFila < 120_000_000_000L) 10_000 else 30_000)
            if (!controle.trabalhando) controle.chamar("envio.conferirFila")
        }
    }
    // A volta do Receber (aberto pelo botao da falta da taxa): le de novo na hora.
    // A tela que estava no topo quando o Receber abriu (esta): de volta a ela, a folha fechou.
    var antesDoReceber by remember { mutableStateOf<Any?>(null) }
    val topo = Navegacao.doTopo
    LaunchedEffect(antesDoReceber, topo) {
        if (antesDoReceber != null && topo === antesDoReceber) {
            // No escopo da tela: zerar a marca relanca este efeito, e a chamada nao pode ser cancelada com ele.
            antesDoReceber = null
            escopo.launch { controle.chamar("envio.disponivel", JSONObject().put("manter", true)) }
        }
    }
    // As ordens limite abertas que vendem este ativo, lidas so na rede dele.
    LaunchedEffect(r.rede, r.ativoID) { controle.chamar("envio.ordens") }

    fun mudar(texto: String, tudo: Boolean) {
        // Enquanto a revisao espera o historico e monta o plano, o valor fica o do toque: as ordens abertas ja foram
        // conferidas com ele, e o plano e comparado com ele (rodada 19 da revisao de seguranca, 06/11/2026). Vale para o campo, o
        // Max e o deslizante, que passam todos por aqui.
        if (controle.trabalhando || falta != null) return
        valor = texto
        escopo.launch { controle.chamar("envio.valor", JSONObject().put("texto", texto).put("tudo", tudo)) }
    }

    Cabecalho(r)
    val mostrado = if (r.tudo) Formato.decimalSimples(r.disponivel, r.casas) else valor
    val tamanho = if (mostrado.length <= 11) 40f else maxOf(18f, 40f * 11 / mostrado.length)
    val densidade = LocalDensity.current
    val fonte = with(densidade) { (tamanho / fontScale).sp }
    // Texto que o leitor nao entende (colado): o campo fica em erro, e nada e adivinhado.
    val ilegivel = !r.tudo && valor.isNotEmpty() && pedido == null
    val estiloDoValor = TextStyle(fontSize = fonte, fontWeight = FontWeight.Bold, color = if (passou || ilegivel) Paleta.baixa else Paleta.tinta, fontFeatureSettings = "tnum")
    // O campo do tamanho do numero: o simbolo vem logo depois, como no iOS.
    val medidor = rememberTextMeasurer()
    val largura = with(densidade) { medidor.measure(MilharNaTela.agrupado(mostrado).ifEmpty { "0" }, estiloDoValor).size.width.toDp() } + 4.dp
    Row(Modifier.padding(top = Espaco.xl), verticalAlignment = Alignment.Bottom, horizontalArrangement = Arrangement.spacedBy(Espaco.xs)) {
        Box(Modifier.weight(1f, fill = false)) {
            if (mostrado.isEmpty()) Text("0", style = estiloDoValor.copy(color = Paleta.tintaMorta))
            // Com o separador de milhar da regiao enquanto digita (pedido do dono, 23/10/2026): so a
            // tela agrupa; o texto e o cursor continuam os do que foi digitado.
            BasicTextField(
                mostrado, { novo ->
                    // A regra unica dos campos de numero (`EntradaDeNumero`, a mesma da troca, da ordem limite e da ponte, e a do
                    // iPhone): o ponto ou a virgula DIGITADOS viram o decimal da regiao; o texto COLADO vai ao leitor sem
                    // conversao ("1.000" no Brasil e mil e aparece "1.000"; "1.5" fica como veio, em erro). Antes todo ponto
                    // colado virava decimal, e "1.000" colado no Brasil valia 1 (pentest final de 07/12/2026).
                    if (novo != mostrado) mudar(EntradaDeNumero.editado(novo, mostrado), false)
                },
                singleLine = true, textStyle = estiloDoValor, cursorBrush = SolidColor(Paleta.acento),
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Decimal, autoCorrectEnabled = false),
                visualTransformation = MilharNaTela, modifier = Modifier.width(largura).focusRequester(foco),
                enabled = falta == null,
            )
        }
        Text(r.simbolo, style = estilo(Tipo.cabecalho), color = Paleta.tintaSuave, maxLines = 1, modifier = Modifier.padding(bottom = 6.dp))
    }
    val preco = r.preco
    if (preco != null && pedido != null) {
        Text(t("≈ %@", Formato.valor(Formato.numero(pedido.toString(), r.casas) * preco, r.moeda)), style = estilo(Tipo.corpo), color = Paleta.tintaSuave)
    }
    Row(Modifier.fillMaxWidth().padding(top = Espaco.lg), verticalAlignment = Alignment.CenterVertically) {
        Text(t("Disponível %@", Formato.cripto(r.disponivel, r.casas, r.simbolo, Formato.EstiloCripto.cheio)), style = estilo(Tipo.nota),
             color = if (passou) Paleta.baixa else Paleta.tintaSuave, modifier = Modifier.weight(1f))
        Box(Modifier.height(28.dp).graphicsLayer { alpha = if (falta == null) 1f else 0.4f }.clip(CircleShape).background(Paleta.trilho).clickable(enabled = falta == null) {
            mudar(valor, true)
            if (!r.motorRespondeu) escopo.launch { controle.chamar("envio.disponivel") }
        }.padding(horizontal = Espaco.sm), contentAlignment = Alignment.Center) {
            Text(t("Máx"), style = estilo(Tipo.rotulo), color = Paleta.tinta)
        }
    }
    Deslizante(limite, pedido, r.tudo, r.casas, ligado = falta == null) { fracao, parte ->
        if (fracao >= 0.995f) mudar(valor, true) else mudar(if (parte.signum() == 0) "" else Formato.decimalSimples(parte.toString(), r.casas), false)
    }
    if (reservado.signum() > 0) {
        Row(Modifier.padding(top = Espaco.sm).heightIn(min = 32.dp).clickable { mostrandoOrdens = true },
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.xxs)) {
            Text(t("%@ em ordens de venda abertas", Formato.cripto(reservado.min(limite).toString(), r.casas, r.simbolo)), style = estilo(Tipo.nota),
                 color = if (passaDoLivre) Paleta.cautela else Paleta.tintaSuave)
            Icone(Icones.avancar, Paleta.tintaApagada, tamanho = 11.dp)
        }
    }
    // Auditoria 4 de 17/12/2026 (como no iOS, 2b4a2353): as ordens abertas nao lidas, ou so a lista da 1inch, ditas na tela.
    when {
        r.ordens?.naoLidas == true ->
            Text(t("As ordens abertas não foram lidas: o que está reservado em ordens de venda não foi lido, e o disponível pode ser menor que o mostrado."),
                 style = estilo(Tipo.nota), color = Paleta.cautela, modifier = Modifier.padding(top = Espaco.xs))
        r.ordens?.umInchNaoLida == true ->
            Text(t("A 1inch não respondeu: o que está reservado em ordens de venda não foi lido, e o disponível pode ser menor que o mostrado."),
                 style = estilo(Tipo.nota), color = Paleta.cautela, modifier = Modifier.padding(top = Espaco.xs))
    }
    r.notaDeReserva?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaApagada, modifier = Modifier.padding(top = Espaco.xs)) }
    r.notaDeTaxa?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaApagada, modifier = Modifier.padding(top = Espaco.xxs)) }
    // No lugar da nota pequena da taxa: o aviso claro de que falta a moeda dela.
    falta?.let { Faixa(TipoDeFaixa.cautela, it.titulo, Modifier.padding(top = Espaco.md), mensagem = it.mensagem) }
    r.ativacao?.let { minimo ->
        Text(if (r.rede == "xrpl") t("Esta conta ainda não existe no %@. Para ativá-la, o primeiro envio precisa ser de %@ ou mais.", r.redeNome, minimo)
             else t("Esta conta ainda não existe na %@. Para ativá-la, o primeiro envio precisa ser de %@ ou mais.", r.redeNome, minimo),
             style = estilo(Tipo.nota), color = Paleta.cautela, modifier = Modifier.padding(top = Espaco.sm))
    }
    // c-218: a troca anterior sem resposta da rede nao segura o envio; so o aviso em cautela (como no iOS).
    r.avisoSemResposta?.let { Faixa(TipoDeFaixa.neutra, it, semFundo = true, modifier = Modifier.padding(top = Espaco.md)) }
    r.erro?.let { Faixa(TipoDeFaixa.falha, it, Modifier.padding(top = Espaco.md)) }
    Spacer(Modifier.weight(1f))
    if (r.conferindoHistorico) {
        Text(t("Conferindo o histórico da rede"), style = estilo(Tipo.nota), color = Paleta.tintaSuave, textAlign = TextAlign.Center,
             modifier = Modifier.fillMaxWidth().padding(bottom = Espaco.xs))
    }
    if (r.conferindoFila) {
        Text(t("Conferindo se a transação anterior já confirmou."), style = estilo(Tipo.nota), color = Paleta.tintaSuave,
             textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth().padding(bottom = Espaco.xs))
    }
    BotaoPrimario(
        falta?.titulo ?: if (passou) t("Saldo insuficiente") else t("Revisar"),
        ligado = falta == null && pedido != null && pedido.signum() > 0 && !passou, carregando = controle.trabalhando,
    ) {
        // Parte do valor esta numa ordem de venda: antes, a folha de liberar.
        if (passaDoLivre) mostrandoOrdens = true else escopo.launch { controle.trabalhar("envio.revisar") }
    }
    falta?.let {
        // O Receber ja na moeda da taxa desta rede; na volta, o disponivel e lido de novo.
        BotaoSecundario(it.receber, Modifier.fillMaxWidth().padding(top = Espaco.sm)) {
            val daqui = Navegacao.doTopo
            Navegacao.folha { FluxoDeReceber(it.ativo) }
            antesDoReceber = daqui
        }
    }
    if (mostrandoOrdens && r.ordens != null) {
        FolhaDasOrdens(controle, r, limite, livre, pedido, aoFechar = { mostrandoOrdens = false }) { texto -> mudar(texto, false) }
    }
}

/**
 * Parte do valor esta numa ordem de venda aberta (o `LockedOrdersSheet` do iOS): para enviar, cancela a ordem antes, ou envia so
 * o que esta livre. O cancelamento passa pela mesma revisao, PIN e assinatura de Ordens abertas, e o valor so fica livre quando a
 * rede confirma (ate la a ordem ainda pode executar). A lista rele a cada 6 s.
 */
@Composable
private fun FolhaDasOrdens(
    controle: ControleDoEnvio, r: RetratoDoEnvio, limite: BigInteger, livre: BigInteger, pedido: BigInteger?, aoFechar: () -> Unit,
    aoEnviarOLivre: (String) -> Unit,
) {
    val ordens = r.ordens ?: return
    LaunchedEffect(Unit) {
        while (true) {
            delay(6_000)
            controle.chamar("envio.ordens")
        }
    }
    fun quantia(valor: BigInteger) = Formato.cripto(valor.toString(), r.casas, r.simbolo)
    val liberado = pedido != null && pedido <= livre
    Folha(t("Moeda em ordem de venda"), aoFechar) { fechar ->
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = Espaco.margem).padding(bottom = Espaco.md),
               verticalArrangement = Arrangement.spacedBy(Espaco.md)) {
            Text(t("Do disponível de %@, %@ estão reservados em ordens de venda abertas. ", quantia(limite), quantia(ordens.reservado.min(limite)))
                     + t("Para enviar %@, cancele a ordem antes. O que ela não vendeu volta a ficar livre na carteira assim que a rede confirmar.", pedido?.let(::quantia) ?: ""),
                 style = estilo(Tipo.corpo), color = Paleta.tintaSuave)
            Column {
                for (ordem in ordens.ordens) {
                    LinhaDaOrdemQueCancela(ordem, ordem.id in ordens.cancelando) { Navegacao.cobrir { RevisaoDoCancelamento(ordem.id) } }
                }
            }
            if (liberado) Faixa(TipoDeFaixa.neutra, t("Liberado. O valor que você digitou já pode ser enviado."))
            when {
                liberado -> BotaoPrimario(t("Continuar o envio")) { fechar {} }
                livre.signum() > 0 -> BotaoSecundario(t("Enviar só o livre, %@", quantia(livre)), Modifier.fillMaxWidth()) {
                    fechar { aoEnviarOLivre(Formato.decimalSimples(livre.toString(), r.casas)) }
                }
            }
        }
    }
}

/** O valor pelo deslizante, de 0 ao disponivel. No fim, vira "enviar tudo" (o motor desconta a taxa). */
@Composable
private fun Deslizante(limite: BigInteger, pedido: BigInteger?, tudo: Boolean, casas: Int, ligado: Boolean = true, aoMudar: (Float, BigInteger) -> Unit) {
    val total = Formato.numero(limite.toString(), casas)
    val fracao = when {
        tudo -> 1f
        pedido == null || total <= 0 -> 0f
        else -> minOf(Formato.numero(pedido.toString(), casas) / total, 1.0).toFloat()
    }
    Column(Modifier.padding(top = Espaco.md)) {
        @Suppress("NAME_SHADOWING") val ligado = ligado && limite.signum() > 0
        fun escolher(nova: Float) {
            val milesimos = BigInteger.valueOf(Math.round(nova.coerceIn(0f, 1f) * 1000.0))
            aoMudar(nova.coerceIn(0f, 1f), paraBaixo(limite * milesimos / BigInteger.valueOf(1000)))
        }
        // Trilho e bolinha proprios: o deslizante do Material tem outro desenho a cada versao.
        BoxWithConstraints(
            Modifier.fillMaxWidth().height(Altura.toque)
                .pointerInput(ligado) {
                    if (!ligado) return@pointerInput
                    detectTapGestures { escolher(it.x / size.width) }
                }
                .pointerInput(ligado) {
                    if (!ligado) return@pointerInput
                    detectHorizontalDragGestures { mudanca, _ -> escolher(mudanca.position.x / size.width) }
                },
            contentAlignment = Alignment.CenterStart,
        ) {
            val bolinha = 26.dp
            Box(Modifier.fillMaxWidth().height(6.dp).clip(CircleShape).background(Paleta.trilho))
            Box(Modifier.fillMaxWidth(fracao).height(6.dp).clip(CircleShape).background(if (ligado) Paleta.acento else Paleta.trilho))
            Box(Modifier.offset(x = (maxWidth - bolinha) * fracao).size(bolinha).clip(CircleShape).background(if (ligado) Paleta.tinta else Paleta.controle))
        }
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
            for (rotulo in listOf("0%", "25%", "50%", "75%", t("Máx"))) Text(rotulo, style = estilo(Tipo.nota), color = Paleta.tintaApagada)
        }
    }
}

/** Para baixo, com 6 algarismos que contam: o deslizante nao enche o campo de casas. */
private fun paraBaixo(valor: BigInteger, significativos: Int = 6): BigInteger {
    val digitos = valor.toString().length
    if (digitos <= significativos) return valor
    val fator = BigInteger.TEN.pow(digitos - significativos)
    return valor / fator * fator
}

// MARK: E6 Revisao


@Composable
private fun ColumnScope.EtapaDaRevisao(controle: ControleDoEnvio, r: RetratoDoEnvio) {
    val escopo = rememberCoroutineScope()
    val plano = r.plano ?: return
    // A renovacao que mudou o valor ou a taxa sobe a versao: o aceite recomeca desmarcado.
    var irreversivel by remember(plano.versao) { mutableStateOf(false) }
    var erro by remember { mutableStateOf<String?>(null) }
    // O deslizar volta ao comeco quando o envio nao sai desta tela.
    var tentativa by remember { mutableIntStateOf(0) }
    // Os dados da rede valem um minuto: perto de vencer, a revisao renova sozinha, aqui mesmo
    // (pedido do dono, 23/10/2026: antes, enviar com o plano vencido voltava a tela do valor).
    LaunchedEffect(plano.venceEm) {
        val espera = plano.venceEm - System.currentTimeMillis() - 5_000
        if (espera > 0) delay(espera)
        if (!controle.trabalhando) controle.chamar("envio.renovar")
    }
    Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(bottom = Espaco.lg)) {
        Text(plano.titulo, style = estilo(Tipo.titulo), color = Paleta.tinta)
        r.preco?.let { preco ->
            Text(t("cerca de %@", Formato.valor(Formato.numero(plano.saida, r.casas) * preco, r.moeda)), style = estilo(Tipo.corpo),
                 color = Paleta.tintaSuave, modifier = Modifier.padding(top = 2.dp))
        }
        // So o destino (e a tag ou o memo dele), como a rede vai ver.
        if (plano.placa.isNotEmpty()) {
            Column(
                Modifier.padding(top = Espaco.lg).fillMaxWidth().background(Paleta.viva, PlacaLaqueada()).padding(Espaco.base),
                verticalArrangement = Arrangement.spacedBy(Espaco.sm),
            ) {
                for (linha in plano.placa) {
                    Column(verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                        Text(linha.rotulo, style = estilo(Tipo.nota), color = Paleta.placaApagada)
                        if (linha.endereco) EnderecoEmBlocos(linha.valor, naPlaca = true)
                        else Text(linha.valor, style = estilo(Tipo.mono), fontWeight = FontWeight.Bold, color = Paleta.placaTinta)
                    }
                }
            }
        }
        LinhasDeRotuloEValor(plano.linhas, Modifier.padding(top = Espaco.lg))
        // O destino que e contrato numa rede EVM: o cartao "Contrato de destino", so aqui na revisao, com o aviso "O destino e um
        // contrato" dentro dele (lendo, no resultado e no erro). O nucleo responde sem leitura no resto, e ai a faixa fica. Nao bloqueia.
        var destinoNoCartao by remember(plano.placa) { mutableStateOf(false) }
        LeituraDoDestino(plano.placa.joinToString("|") { it.valor }, Modifier.padding(top = Espaco.sm)) { destinoNoCartao = it }
        val avisoDoContrato = t("O destino é um contrato, não uma carteira comum.")
        for (aviso in plano.avisos) {
            if (destinoNoCartao && aviso == avisoDoContrato) continue
            Faixa(TipoDeFaixa.cautela, aviso, Modifier.padding(top = Espaco.sm))
        }
        // A conta com contrato instalado (EIP-7702): tirar o contrato, na rede em que ele foi visto (08/12/2026), como no iOS.
        app.escalibur.wallet.ui.ajustes.BotaoDeRemoverContrato(plano.removerContrato, Modifier.padding(top = Espaco.xs))
        if (plano.mudou) {
            Faixa(TipoDeFaixa.neutra, t("Os dados da rede foram renovados e o valor ou a taxa mudaram. Confira e confirme de novo."),
                  Modifier.padding(top = Espaco.md))
        }
        (erro ?: r.erro)?.let { Faixa(TipoDeFaixa.falha, it, Modifier.padding(top = Espaco.md)) }
    }
    Aceite(irreversivel, t("Sei que este envio não pode ser desfeito. Depois de confirmado na rede, ninguém consegue devolver, nem a Escalibur.")) { irreversivel = it }
    // Deslizar para enviar, o mesmo dos passos que pedem atencao (pedido do dono, 23/10/2026): um toque
    // sem querer nao manda dinheiro.
    Box(Modifier.padding(top = Espaco.sm)) {
        key(tentativa, plano.versao) {
            DeslizeParaSeguir(plano.titulo, ligado = irreversivel && !controle.trabalhando) {
                escopo.launch {
                    erro = null
                    erro = assinar(controle, r, plano.titulo, plano.versao)
                    if (controle.retrato?.etapa == "revisao") tentativa++
                }
            }
        }
    }
    if (r.primeiroEnvio) {
        Text(t("Primeiro envio para este endereço? Mandar um valor pequeno antes é a forma mais barata de conferir."), style = estilo(Tipo.nota),
             color = Paleta.tintaApagada, textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth().padding(top = Espaco.sm))
    }
}

/**
 * Assina e transmite. A carteira com passphrase pede ela antes da biometria ou do PIN; o nucleo
 * confere dentro do assinador. `versao` e a da revisao que o dono aceitou ao deslizar: se a renovacao
 * trocou a taxa ou o valor enquanto a passphrase ou o PIN eram pedidos, o nucleo nao assina. Devolve o
 * texto do erro, ou nil.
 */
private suspend fun assinar(controle: ControleDoEnvio, r: RetratoDoEnvio, motivo: String, versao: Int): String? {
    if (r.semConferencia) return t("Esta versão do app não consegue conferir a passphrase desta carteira, e ela não assina aqui. As palavras com a passphrase continuam abrindo a carteira em qualquer carteira BIP-39.")
    var passphrase: PedidoDePassphrase.Resposta? = null
    if (r.pedePassphrase) passphrase = PedidoDePassphrase.pedir(r.nomeDaCarteira) ?: return null
    controle.trabalhando = true
    try {
        // A passphrase vai para o nucleo antes do PIN, num buffer seguro dele, e a daqui sai zerada ja: assinar e transmitir
        // estao na mesma chamada, e a copia daqui vivia ate o fim da transmissao (05/11/2026). Entregue com o app ja no
        // fundo, ela sai e nada segue: o PIN abriria no fundo.
        passphrase?.let { Api.comSegredo("passphrase.entregar", JSONObject(), it.bytes) }
        if (passphrase != null && !app.escalibur.wallet.ui.Ciclo.primeiroPlano) return null
        Autorizacao.tentando(motivo) { credencial ->
            val corpo = JSONObject().put("credencial", credencial.json()).put("versao", versao)
            passphrase?.folga?.let { corpo.put("folga", it) }
            // Play 1016 (17/12/2026): o "enviando" tira a revisao (e o escopo que lancou esta chamada) da composicao, e a
            // resposta caia com o cancelamento. A chamada e a aplicacao do retrato final nao sao canceladas.
            withContext(NonCancellable) { controle.aplicar(Api.comSegredo("envio.assinar", corpo, *credencial.partes())) }
        }
        return null
    } catch (falha: FalhaDoNucleo) {
        controle.chamar("envio.estado")
        return when (falha.codigo) {
            "passphrase.errada" -> t("A passphrase não confere. Nada foi assinado. Escreva igual ao que você anotou: maiúscula, acento e espaço contam.")
            "passphrase.espera" -> t("Muitas passphrases erradas. Tente de novo às %@.", Formato.relogio(Date(falha.dados.optDouble("ate", 0.0).toLong())))
            "envio.pedePassphrase" -> t("A folga da passphrase acabou. Toque de novo para enviar.")
            "envio.motor" -> falha.dados.optString("mensagem", "").ifEmpty { null } ?: t("O envio não saiu. Nada foi debitado.")
            else -> Autorizacao.mensagemDeRecusa(falha) ?: t("O envio não saiu. Nada foi debitado.")
        }
    } finally {
        passphrase?.bytes?.fill(0)
        if (passphrase != null) runCatching { app.escalibur.wallet.nucleo.Nucleo.chamar("passphrase.descartar", "{}") }
        controle.trabalhando = false
    }
}

// MARK: E8 Status

@Composable
private fun ColumnScope.EtapaDoStatus(controle: ControleDoEnvio, r: RetratoDoEnvio) {
    val contexto = LocalContext.current
    val resultado = r.resultado
    // A rede de seguranca (17/12/2026, Play 1016): ninguem mais espera a resposta da assinatura e a etapa ainda e "enviando":
    // o estado vem do nucleo, de 3 em 3 s, ate sair dela.
    LaunchedEffect(r.etapa, controle.trabalhando) {
        if (r.etapa != "enviando" || controle.trabalhando) return@LaunchedEffect
        while (controle.retrato?.etapa == "enviando") {
            delay(3_000)
            controle.chamar("envio.estado")
        }
    }
    // Enviado: pergunta a rede pela confirmacao, ate ela responder.
    LaunchedEffect(r.etapa, resultado?.id) {
        if (r.etapa != "enviado" || resultado == null) return@LaunchedEffect
        // Rede lenta: a cada 15 s, por 10 minutos. Rede rapida: a cada 3 s nos 2 primeiros minutos e a cada 6 s ate os 6
        // minutos (como no iOS). Antes parava em 2 minutos, e o "venceu" da Solana chegava depois: a tela ficava em
        // "pendente" para sempre (08/12/2026).
        val lenta = r.tempoDeConfirmacao > 60
        var passado = 0L
        while (passado < (if (lenta) 600_000L else 360_000L)) {
            controle.chamar("envio.acompanhar")
            if (controle.retrato?.resultado?.situacao != "pendente") return@LaunchedEffect
            val pausa = if (lenta) 15_000L else if (passado < 120_000L) 3_000L else 6_000L
            delay(pausa)
            passado += pausa
        }
    }
    Spacer(Modifier.weight(1f))
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
        if (r.etapa == "enviando") {
            // A moeda indo para a carteira de destino, como na troca.
            IndicadorDaTroca({ LogoDaMoeda(r.coingecko, r.simbolo, 56.dp, rede = r.rede, redeCoingecko = r.redeCoingecko, naoConferido = !r.conferido) },
                             { DestinoDoEnvio() })
            Text(t("Enviando"), style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(top = Espaco.lg))
            Text(r.linhaDoEnvio, style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center, modifier = Modifier.padding(top = Espaco.xs))
        } else if (resultado?.situacao == "falhou") {
            Icone(Icones.falha, Paleta.baixa, tamanho = 44.dp)
            Text(t("A rede recusou o envio"), style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(top = Espaco.md))
            Text(resultado.detalhe ?: "", style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center, modifier = Modifier.padding(top = Espaco.xs))
        } else {
            // So a moeda, sem o selo da rede por cima (pedido do dono, 23/10/2026), girando com o visto.
            MoedaQueVira({ LogoDaMoeda(r.coingecko, r.simbolo, 80.dp, anel = Paleta.corpo, naoConferido = !r.conferido) })
            Text(t("Enviado"), style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(top = Espaco.lg))
            Text(r.linhaDoEnvio, style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center, modifier = Modifier.padding(top = Espaco.xs))
            // Confirmado, nada: a linha "confirmado na rede, com X confirmacoes" saiu (pedido do dono,
            // 23/10/2026). Antes de confirmar, quanto costuma levar.
            if (resultado?.situacao != "confirmado" && !r.longe) Row(Modifier.padding(top = Espaco.md), verticalAlignment = Alignment.CenterVertically,
                                                         horizontalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                run {
                    Girando(Paleta.tintaSuave, 14.dp)
                    Text(
                        when {
                            r.familia == "utxo" -> t("A primeira confirmação leva cerca de %lld minutos. Pode fechar o app.", r.tempoDeConfirmacao / 60)
                            r.rede == "xrpl" -> t("Confirmando no %@, cerca de %lld segundos.", r.redeNome, r.tempoDeConfirmacao)
                            else -> t("Confirmando na %@, cerca de %lld segundos.", r.redeNome, r.tempoDeConfirmacao)
                        },
                        style = estilo(Tipo.nota), color = Paleta.tintaSuave,
                    )
                }
            }
        }
    }
    Spacer(Modifier.weight(1f))
    val url = resultado?.urlDoExplorador
    if (url != null) {
        BotaoSecundario(t("Ver no %@", resultado.explorador ?: t("explorador"))) {
            runCatching { contexto.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
        }
    }
    if (r.etapa != "enviando") BotaoPrimario(t("Concluir"), Modifier.padding(top = Espaco.sm)) { Navegacao.fechar() }
}

/** Transmitido sem resposta certa: so os mesmos bytes podem ir de novo, nunca outro envio. */
@Composable
private fun ColumnScope.EtapaIncerta(controle: ControleDoEnvio, r: RetratoDoEnvio) {
    val escopo = rememberCoroutineScope()
    val contexto = LocalContext.current
    LaunchedEffect(r.resultado?.id) {
        repeat(40) {
            delay(if (r.tempoDeConfirmacao > 60) 15_000L else 4_000L)
            if (controle.retrato?.etapa != "incerto") return@LaunchedEffect
            controle.chamar("envio.acompanhar")
        }
    }
    Spacer(Modifier.weight(1f))
    Icone(Icones.pergunta, Paleta.cautela, tamanho = 44.dp)
    Text(t("Não deu para confirmar o envio"), style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(top = Espaco.md))
    Text(t("A rede não respondeu com certeza, e a transação assinada pode já estar a caminho. Não monte outro envio: transmitir de novo usa os mesmos dados e não paga duas vezes. O app continua perguntando à rede por esta transação."),
         style = estilo(Tipo.corpo), color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.xs))
    r.detalheIncerto?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaApagada, modifier = Modifier.padding(top = Espaco.sm)) }
    Spacer(Modifier.weight(1f))
    val resultado = r.resultado
    val url = resultado?.urlDoExplorador
    if (url != null) {
        BotaoSecundario(t("Procurar no %@", resultado.explorador ?: t("explorador"))) {
            runCatching { contexto.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
        }
    }
    BotaoPrimario(t("Transmitir de novo"), Modifier.padding(top = Espaco.sm), carregando = controle.trabalhando) {
        escopo.launch { controle.trabalhar("envio.retransmitir") }
    }
    BotaoTerciario(t("Fechar e acompanhar na Atividade"), Modifier.fillMaxWidth()) { Navegacao.fechar() }
}

/**
 * "Ainda não há ativos para enviar" (o EmptySendArt do iOS): o disco de enviar no centro, com a seta
 * subindo e voltando sem levar nada; em volta, onde estariam as moedas, so lugares vazios tracejados,
 * girando devagar. Com o movimento reduzido, parado.
 */
@Composable
private fun ArteDoEnvioVazio(altura: androidx.compose.ui.unit.Dp, modifier: Modifier = Modifier) {
    val parado = app.escalibur.wallet.ui.comp.movimentoReduzido()
    val agora by app.escalibur.wallet.ui.comp.relogio(parado)
    val lugares = 8
    androidx.compose.foundation.layout.BoxWithConstraints(modifier.fillMaxWidth().height(altura), contentAlignment = Alignment.Center) {
        val raio = minOf(maxWidth, maxHeight) / 2 - 18.dp
        val tempo = if (parado) 0.0 else agora.toDouble()
        androidx.compose.foundation.Canvas(Modifier.fillMaxSize()) {
            val centro = center
            val r = raio.toPx()
            drawCircle(Paleta.borda, r, centro, style = androidx.compose.ui.graphics.drawscope.Stroke(1.dp.toPx()))
            val tracejado = androidx.compose.ui.graphics.PathEffect.dashPathEffect(floatArrayOf(3.dp.toPx(), 4.dp.toPx()))
            for (i in 0 until lugares) {
                val angulo = tempo / 70 * 2 * Math.PI + i.toDouble() / lugares * 2 * Math.PI
                // Cada lugar vazio respira em defasagem: nada chega a ocupar.
                val respiro = if (parado) 0.5 else (kotlin.math.sin(tempo * 1.6 + i) + 1) / 2
                val ponto = androidx.compose.ui.geometry.Offset(centro.x + r * kotlin.math.cos(angulo).toFloat(), centro.y + r * kotlin.math.sin(angulo).toFloat())
                drawCircle(Paleta.bordaForte.copy(alpha = (0.45 + 0.4 * respiro).toFloat()), 15.dp.toPx() - 0.75.dp.toPx(), ponto,
                           style = androidx.compose.ui.graphics.drawscope.Stroke(1.5.dp.toPx(), pathEffect = tracejado))
            }
        }
        // A seta sobe e sai pelo alto do disco; volta por baixo. Sobe vazia: nao ha o que levar.
        val fase = if (parado) 0.0 else (tempo % 2.4) / 2.4
        val (desvio, opacidade) = when {
            fase < 0.45 -> { val x = fase / 0.45; (-(x * x) * 70).toFloat() to (1 - x).toFloat() }
            fase < 0.7 -> { val x = (fase - 0.45) / 0.25; ((1 - x) * 40).toFloat() to x.toFloat() }
            else -> 0f to 1f
        }
        Box(Modifier.size(104.dp).clip(CircleShape).background(Paleta.trilho).border(1.dp, Paleta.borda, CircleShape), contentAlignment = Alignment.Center) {
            Icone(Icones.enviar, Paleta.tinta, tamanho = 38.dp,
                  modifier = Modifier.graphicsLayer { translationY = desvio * density; alpha = opacidade })
        }
    }
}
