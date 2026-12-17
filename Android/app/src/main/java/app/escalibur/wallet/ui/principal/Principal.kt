package app.escalibur.wallet.ui.principal

import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.statusBarsPadding
import app.escalibur.wallet.ui.comp.seguraToques
import androidx.activity.compose.PredictiveBackHandler
import androidx.compose.animation.core.tween
import androidx.compose.runtime.key
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.windowInsetsTopHeight
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.snapshots.SnapshotStateList
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.unit.Velocity
import app.escalibur.wallet.ui.tema.Raio
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.spring
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import app.escalibur.wallet.ui.comp.LocalEspacoDaBarra
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import app.escalibur.wallet.ui.comp.ComVidro
import app.escalibur.wallet.ui.comp.Vidros
import app.escalibur.wallet.ui.comp.vidro
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Letra
import kotlinx.coroutines.launch
import kotlin.math.abs
import kotlin.math.roundToInt
import app.escalibur.wallet.ui.App
import app.escalibur.wallet.ui.abertura.OfertaDeBiometria
import app.escalibur.wallet.ui.carteira.AdicionarCarteira
import app.escalibur.wallet.ui.carteira.TelaDaCarteira
import app.escalibur.wallet.ui.comp.Icone
import app.escalibur.wallet.ui.comp.Icones
import app.escalibur.wallet.ui.comp.toqueDeSelecao
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Paleta

enum class Aba { carteira, mercado, trocar, atividade, ajustes }

/**
 * A navegacao do iOS. Cada aba tem a sua pilha (empurrar abre dentro da aba, com a barra de abas
 * por cima, e trocar de aba guarda onde cada uma estava). Por cima de tudo, inclusive da barra,
 * ficam os fluxos de tela cheia (o `fullScreenCover`: enviar, revisar uma troca) e as folhas (o
 * `sheet`: receber, salvar um endereco). Voltar fecha o de cima.
 */
object Navegacao {
    var aba by mutableStateOf(Aba.carteira)
    private val pilhas = Aba.entries.associateWith { mutableStateListOf<Entrada>() }

    /** As telas empurradas na aba aberta. */
    val pilha: SnapshotStateList<Entrada> get() = pilhas.getValue(aba)

    fun pilhaDa(aba: Aba): SnapshotStateList<Entrada> = pilhas.getValue(aba)

    /** Os fluxos de tela cheia e as folhas, por cima de tudo. */
    val sobre = mutableStateListOf<Entrada>()

    enum class Modo { empurrada, coberta, folha }

    /**
     * Uma tela aberta. `posicao` vai de 1 (fora: a direita, se empurrada; embaixo, se coberta ou
     * folha) a 0 (no lugar).
     */
    /** `rolaNaMedia`: na altura media, o dedo rola o conteudo, e a folha so cresce pela alca ou pelo cabecalho (o
     * seletor de carteiras com muitas carteiras, pedido do dono de 08/11/2026). `ajustada`: a folha na altura do que ela
     * mostra (`alturaDoConteudo`, medida por ela), sem puxar para o alto; passando da tela, para no alto e o meio rola (o
     * `FittedScrollSheet` do iOS). Antes da medida, a altura media. */
    class Entrada(val modo: Modo, val media: Boolean = false, val rolaNaMedia: Boolean = false, val ajustada: Boolean = false,
                  val tela: @Composable () -> Unit) {
        val posicao = Animatable(1f)
        var saindo by mutableStateOf(false)
        /** A folha na altura media (metade da tela) ou ja puxada para cima. */
        var alta by mutableStateOf(!media)
        /** De 0 (na altura media) a 1 (no alto): quanto o que fica atras encolhe. */
        val subida = Animatable(if (media) 0f else 1f)
        /** Quem abriu fica sabendo quando ela termina de sair (a folha aberta de dentro de uma tela). */
        var aoSair: (() -> Unit)? = null
        /** A folha `ajustada`: a altura que ela pede, em pixels; 0 antes da primeira medida. */
        var alturaDoConteudo by mutableFloatStateOf(0f)
    }

    /** Empurra na aba aberta; dentro de um fluxo de tela cheia ou de uma folha, empurra nele. */
    fun abrir(tela: @Composable () -> Unit) {
        (if (sobre.isNotEmpty()) sobre else pilha).add(Entrada(Modo.empurrada, tela = tela))
    }

    /** O fluxo de tela cheia: sobe de baixo e cobre a barra de abas. */
    fun cobrir(tela: @Composable () -> Unit) { sobre.add(Entrada(Modo.coberta, tela = tela)) }

    /** A folha: sobe de baixo, e o que fica atras recua. */
    fun folha(media: Boolean = false, tela: @Composable () -> Unit) { sobre.add(Entrada(Modo.folha, media, tela = tela)) }

    /** A de cima, entre todas: a que o voltar fecha. */
    val doTopo: Entrada? get() = sobre.lastOrNull { !it.saindo } ?: pilha.lastOrNull { !it.saindo }

    /** Fecha a de cima: ela sai deslizando e so entao deixa a pilha. */
    fun fechar() { doTopo?.saindo = true }

    /** Volta a aba aberta para o comeco: so a de cima sai deslizando, como no iOS. */
    fun voltarAoComeco(aba: Aba) {
        val lista = pilhaDa(aba)
        val topo = lista.lastOrNull() ?: return
        lista.retainAll { it === topo }
        topo.saindo = true
    }

    fun fecharTudo() {
        sobre.clear()
        pilha.clear()
    }

    /** Travou: as folhas e as telas cheias saem (o Receber, o envio, a folha de adicionar moeda) e nao voltam depois do PIN.
     * As abas e as pilhas de cada aba ficam, como as do iPhone (`Router.closeOnLock`). */
    fun fecharAoTravar() {
        sobre.clear()
    }

    /** O app apagado volta ao comeco: a carteira nova abre na aba Carteira, sem tela aberta em lugar nenhum. */
    fun recomecar() {
        aba = Aba.carteira
        pilhas.values.forEach { it.clear() }
        sobre.clear()
    }

    fun remover(entrada: Entrada) {
        sobre.remove(entrada)
        pilhas.values.forEach { it.remove(entrada) }
    }

    /** So no build de depuracao: a tela pedida pelo adb, aberta depois de destrancar (e de novo a cada pedido). */
    var telaDeDepuracao by mutableStateOf<String?>(null)
}

/** O app destrancado. Sem carteira: a oferta da biometria (uma vez) e a primeira carteira. */
@Composable
fun Principal() {
    val estado = App.estado
    // Travou e esta tela ainda esmaece (os 150 ms do `Crossfade` da Raiz): o estado ja e o travado, com a lista de carteiras
    // vazia, e o ramo de baixo mostrava "Sua primeira carteira" por um instante (teste no emulador de 11/12/2026). Nada da
    // carteira nem dessa oferta aparece enquanto sai.
    if (estado.fase != "unlocked") {
        androidx.compose.foundation.layout.Box(Modifier.fillMaxSize())
        return
    }
    var ofereceuBiometria by rememberSaveable { mutableStateOf(false) }
    var primeiraVez by rememberSaveable { mutableStateOf(estado.carteiras.isEmpty()) }
    if (estado.carteiras.isEmpty() || primeiraVez) {
        // Sem carteira ainda nao ha abas, mas as folhas que a primeira abre (a lista de palavras,
        // o "Sobre o Safe Keyboard") vem da mesma pilha: as camadas ficam por cima daqui tambem.
        BoxWithConstraints(Modifier.fillMaxSize()) {
            VoltarDoTopo()
            if (!ofereceuBiometria && estado.biometriaPronta && !estado.biometriaLigada && !estado.reforcado) {
                OfertaDeBiometria { ofereceuBiometria = true }
            } else {
                AdicionarCarteira(primeira = true) { primeiraVez = false }
            }
            Camadas(Navegacao.sobre, constraints.maxWidth.toFloat(), constraints.maxHeight.toFloat())
        }
        return
    }
    // Um envelope aberto em outro app: a tela de abrir envelope com ele, por cima de tudo (o `incomingEnvelope` do iOS).
    androidx.compose.runtime.LaunchedEffect(app.escalibur.wallet.ui.envelope.EnvelopeRecebido.uri) {
        val uri = app.escalibur.wallet.ui.envelope.EnvelopeRecebido.uri ?: return@LaunchedEffect
        val origem = app.escalibur.wallet.ui.envelope.EnvelopeRecebido.origem
        app.escalibur.wallet.ui.envelope.EnvelopeRecebido.uri = null
        // Como a notificacao: com um envio, troca ou ponte em revisao, transmitindo ou sem resposta, outro
        // app nao fecha a tela com um arquivo qualquer (auditoria de 30/10/2026).
        val critica = runCatching { app.escalibur.wallet.nucleo.Api.objeto("operacao.critica").optBoolean("critica") }.getOrDefault(false)
        if (critica) return@LaunchedEffect
        Navegacao.fecharTudo()
        Navegacao.cobrir { app.escalibur.wallet.ui.envelope.FluxoDeAbrirEnvelope(inicial = uri, origem = origem) }
    }
    if (app.escalibur.wallet.BuildConfig.DEBUG) {
        androidx.compose.runtime.LaunchedEffect(Navegacao.telaDeDepuracao) {
            val tela = Navegacao.telaDeDepuracao ?: return@LaunchedEffect
            Navegacao.telaDeDepuracao = null
            Navegacao.fecharTudo()
            if (tela.startsWith("enviar-")) Navegacao.cobrir { app.escalibur.wallet.ui.enviar.FluxoDeEnviar("demo:" + tela.removePrefix("enviar-")) }
            // "Renovar todas" (16/12/2026): cada etapa do lote com ordens de exemplo; "renovar-faixa" e a faixa da lista de ordens.
            if (tela == "renovar-faixa") {
                runCatching { app.escalibur.wallet.nucleo.Api.objeto("ordens.renovarTodas.demo", org.json.JSONObject().put("etapa", "faixa")) }
                Navegacao.aba = Aba.trocar
                app.escalibur.wallet.ui.trocar.ControleDasOrdens.reler()
            } else if (tela.startsWith("renovar-")) {
                app.escalibur.wallet.ui.trocar.RenovarTodas.demonstrar(tela.removePrefix("renovar-"))
            }
            when (tela) {
                // Como no importar: o fechar no alto, abaixo da barra de status.
                "checagem" -> Navegacao.cobrir {
                    Column(Modifier.fillMaxSize().statusBarsPadding().navigationBarsPadding()) {
                        app.escalibur.wallet.ui.comp.CabecalhoDeFolha("", { Navegacao.fechar() })
                        app.escalibur.wallet.ui.novacarteira.VerificacaoDoAparelho(t("Deslize para digitar as palavras"), criando = false) { Navegacao.fechar() }
                    }
                }
                "receber" -> Navegacao.folha { app.escalibur.wallet.ui.receber.FluxoDeReceber() }
                "receber-btc" -> Navegacao.folha { app.escalibur.wallet.ui.receber.FluxoDeReceber("bitcoin:native") }
                "copia-primeiro" -> App.estado.carteira?.let { c -> Navegacao.folha { app.escalibur.wallet.ui.receber.AntesDaCopia(c) } }
                "lacrar" -> App.estado.carteira?.let { c -> Navegacao.cobrir { app.escalibur.wallet.ui.envelope.FluxoDeLacrar(c) } }
                // As etapas do lacre sem abrir a carteira (como o `-tela lacrando` do iOS): nada e cifrado.
                "lacrar-criar", "lacrar-propria", "lacrar-repetir", "lacrando" -> App.estado.carteira?.let { c ->
                    Navegacao.cobrir { app.escalibur.wallet.ui.envelope.FluxoDeLacrar(c, demo = tela) }
                }
                "abrir" -> Navegacao.cobrir { app.escalibur.wallet.ui.envelope.FluxoDeAbrirEnvelope() }
                "adicionar" -> Navegacao.cobrir { AdicionarCarteira(primeira = false) { Navegacao.fechar() } }
                "seguranca" -> { Navegacao.aba = Aba.ajustes; Navegacao.abrir { app.escalibur.wallet.ui.ajustes.TelaDeSeguranca() } }
                "bloqueio" -> { Navegacao.aba = Aba.ajustes; Navegacao.abrir { app.escalibur.wallet.ui.ajustes.BloquearApp() } }
                "remover" -> App.estado.carteira?.let { carteira ->
                    Navegacao.cobrir { app.escalibur.wallet.ui.carteira.TelaDeRemover(carteira) { Navegacao.fechar() } }
                }
                "redes" -> { Navegacao.aba = Aba.ajustes; Navegacao.abrir { app.escalibur.wallet.ui.ajustes.TelaDeRedes() } }
                "alertas" -> { Navegacao.aba = Aba.ajustes; Navegacao.abrir { app.escalibur.wallet.ui.avisos.TelaDosAlertas() } }
                "recebimento" -> { Navegacao.aba = Aba.ajustes; Navegacao.abrir { app.escalibur.wallet.ui.avisos.TelaDoRecebimento() } }
                "suporte" -> { Navegacao.aba = Aba.ajustes; Navegacao.abrir { app.escalibur.wallet.ui.ajustes.TelaDeSuporte() } }
                "sobre" -> { Navegacao.aba = Aba.ajustes; Navegacao.abrir { app.escalibur.wallet.ui.ajustes.TelaSobre() } }
                "contatos" -> { Navegacao.aba = Aba.ajustes; Navegacao.abrir { app.escalibur.wallet.ui.ajustes.TelaDeContatos() } }
                "carteiras" -> { Navegacao.aba = Aba.ajustes; Navegacao.abrir { app.escalibur.wallet.ui.ajustes.TelaDeCarteiras() } }
                "superseguranca" -> { Navegacao.aba = Aba.ajustes; Navegacao.abrir { app.escalibur.wallet.ui.ajustes.TelaDoSuperSecurity() } }
                "gerenciar" -> Navegacao.abrir { app.escalibur.wallet.ui.carteira.TelaDeGerenciarAtivos() }
                "moeda-custom" -> Navegacao.folha { app.escalibur.wallet.ui.carteira.AdicionarMoedaCustom { Navegacao.fechar() } }
                "mercado" -> Navegacao.aba = Aba.mercado
                // Os saldos e as idades de cotacao de exemplo da Carteira (`Saldos.demo` do nucleo, como o `-tela
                // carteira-desatualizada` do iOS): `precos`, so o ETH de 2 horas atras; `sem-fonte`, a leitura de precos sem resposta.
                "carteira-precos", "carteira-sem-fonte" -> {
                    Navegacao.aba = Aba.carteira
                    runCatching { app.escalibur.wallet.nucleo.Api.objeto("saldos.demo", org.json.JSONObject().put("estado", tela.removePrefix("carteira-"))) }
                    app.escalibur.wallet.ui.carteira.Saldos.atualizar(true)
                }
                "trocar" -> Navegacao.aba = Aba.trocar
                "atividade" -> Navegacao.aba = Aba.atividade
                "ajustes" -> Navegacao.aba = Aba.ajustes
            }
        }
    }
    app.escalibur.wallet.ui.avisos.VigiasDaSessao()
    app.escalibur.wallet.ui.trocar.PerguntaDasVencidas()
    // A barra flutua sobre o conteudo, como no iOS 26: com navegacao por gestos, no lugar da barra
    // do iPhone; com os tres botoes do Android, logo acima deles.
    val navegacao = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()
    val folga = if (navegacao <= 28.dp) 20.dp else navegacao + 6.dp
    val abas = rememberSaveableStateHolder()
    BoxWithConstraints(Modifier.fillMaxSize().background(Color.Black)) {
        val largura = constraints.maxWidth.toFloat()
        val altura = constraints.maxHeight.toFloat()
        // Antes das telas: o voltar de dentro de uma tela (um passo de um fluxo) vem depois e tem a vez.
        VoltarDoTopo()
        Box(Modifier.fillMaxSize().recuo(Navegacao.sobre.firstOrNull(), largura)) {
            ComVidro(Modifier.fillMaxSize(), frente = { BarraDeAbas(folga, Modifier.align(Alignment.BottomCenter)) }) {
                Box(Modifier.fillMaxSize().background(Paleta.vazio)) {
                    CompositionLocalProvider(LocalEspacoDaBarra provides folga + AlturaDaBarra + Espaco.md) {
                        // Cada aba guarda onde estava (a rolagem, as telas abertas), como as abas do iOS.
                        abas.SaveableStateProvider(Navegacao.aba) {
                            val pilha = Navegacao.pilha
                            Box(Modifier.fillMaxSize().recuo(pilha.firstOrNull(), largura)) {
                                when (Navegacao.aba) {
                                    Aba.carteira -> TelaDaCarteira()
                                    Aba.mercado -> app.escalibur.wallet.ui.mercado.TelaDoMercado()
                                    Aba.trocar -> app.escalibur.wallet.ui.trocar.TelaDeTrocar()
                                    Aba.atividade -> app.escalibur.wallet.ui.atividade.TelaDeAtividade()
                                    Aba.ajustes -> app.escalibur.wallet.ui.ajustes.TelaDeAjustes()
                                }
                            }
                            Camadas(pilha, largura, altura)
                            // A faixa da barra de status leva o fundo da tela, chapado: o conteudo rolado
                            // some por baixo do relogio e da bateria, como no iOS.
                            Box(Modifier.fillMaxWidth().windowInsetsTopHeight(WindowInsets.statusBars).background(Paleta.vazio))
                        }
                    }
                }
            }
        }
        Camadas(Navegacao.sobre, largura, altura)
    }
}

/**
 * Cada tela aberta, com o movimento do iOS: a empurrada entra da direita por cima da anterior, que
 * recua um terco e escurece; a de tela cheia sobe de baixo; a folha sobe de baixo, com os cantos de
 * cima redondos, e o que fica atras encolhe um pouco e escurece. Fechar faz o caminho inverso.
 */
@Composable
private fun Camadas(entradas: SnapshotStateList<Navegacao.Entrada>, largura: Float, altura: Float) {
    entradas.forEachIndexed { indice, entrada ->
        key(entrada) {
            LaunchedEffect(entrada.saindo) {
                if (entrada.saindo) {
                    entrada.posicao.animateTo(1f, tween(if (entrada.modo == Navegacao.Modo.empurrada) 320 else 340, easing = CurvaDoIos))
                    Navegacao.remover(entrada)
                    entrada.aoSair?.invoke()
                } else if (entrada.posicao.value > 0f) {
                    entrada.posicao.animateTo(0f, tween(if (entrada.modo == Navegacao.Modo.empurrada) 420 else 460, easing = CurvaDoIos))
                }
            }
            val deCima = entradas.getOrNull(indice + 1)
            when (entrada.modo) {
                Navegacao.Modo.folha -> Folha(entrada, deCima, largura, altura)
                else -> Box(
                    Modifier.fillMaxSize()
                        .graphicsLayer {
                            if (entrada.modo == Navegacao.Modo.empurrada) translationX = largura * entrada.posicao.value
                            else translationY = altura * entrada.posicao.value
                        }
                        .recuo(deCima, largura)
                        .background(Paleta.vazio)
                        .seguraToques(),
                ) { entrada.tela() }
            }
        }
    }
}

/**
 * A folha do iOS: comeca logo abaixo da barra de status, com os cantos de cima redondos. Arrastada
 * para baixo (pelo conteudo ja no topo, ou por onde nao rola), desce junto com o dedo; soltou depois
 * de um quarto, ou num gesto rapido, fecha.
 */
@Composable
private fun Folha(entrada: Navegacao.Entrada, deCima: Navegacao.Entrada?, largura: Float, altura: Float) {
    val escopo = rememberCoroutineScope()
    val densidade = androidx.compose.ui.platform.LocalDensity.current
    val topoAlto = with(densidade) { (WindowInsets.statusBars.asPaddingValues().calculateTopPadding() + 10.dp).toPx() }
    // Na altura media, a folha comeca na metade da tela; puxada para cima, vai ate o alto. A ajustada, na altura que pede.
    val topoMedio = if (entrada.ajustada && entrada.alturaDoConteudo > 0f) maxOf(topoAlto, altura - entrada.alturaDoConteudo) else altura * 0.5f
    val topoAnimado by androidx.compose.animation.core.animateFloatAsState(if (entrada.alta) topoAlto else topoMedio,
        spring(dampingRatio = 0.86f, stiffness = 420f), label = "detent")
    val topo = with(densidade) { topoAnimado.toDp() }
    LaunchedEffect(entrada.alta) { entrada.subida.animateTo(if (entrada.alta) 1f else 0f, spring(dampingRatio = 0.86f, stiffness = 420f)) }
    val alturaDaFolha = altura - topoAnimado
    fun soltar(velocidade: Float) {
        escopo.launch {
            if (entrada.posicao.value > 0.25f || velocidade > 1800f) entrada.saindo = true
            else entrada.posicao.animateTo(0f, spring(dampingRatio = 0.86f, stiffness = 420f))
        }
    }
    val arraste = remember(entrada) {
        object : NestedScrollConnection {
            override fun onPreScroll(available: Offset, source: NestedScrollSource): Offset {
                // Na altura media, o dedo subindo leva a folha para o alto primeiro (a que rola na media, nao).
                if (available.y < -2f && !entrada.alta && !entrada.rolaNaMedia && !entrada.ajustada && entrada.posicao.value <= 0f) {
                    entrada.alta = true
                    return Offset(0f, available.y)
                }
                // Folha ja descida e o dedo subindo: primeiro a folha volta para o lugar.
                if (available.y < 0 && entrada.posicao.value > 0f && !entrada.saindo) {
                    val antes = entrada.posicao.value
                    val depois = (antes + available.y / alturaDaFolha).coerceAtLeast(0f)
                    escopo.launch { entrada.posicao.snapTo(depois) }
                    return Offset(0f, (depois - antes) * alturaDaFolha)
                }
                return Offset.Zero
            }

            override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource): Offset {
                // O conteudo no topo e o dedo descendo: a folha desce junto.
                if (available.y > 0 && source == NestedScrollSource.UserInput && !entrada.saindo) {
                    escopo.launch { entrada.posicao.snapTo((entrada.posicao.value + available.y / alturaDaFolha).coerceIn(0f, 1f)) }
                    return Offset(0f, available.y)
                }
                return Offset.Zero
            }

            override suspend fun onPreFling(available: Velocity): Velocity {
                if (entrada.posicao.value > 0f && !entrada.saindo) {
                    soltar(available.y)
                    return available
                }
                return Velocity.Zero
            }
        }
    }
    Box(
        Modifier.fillMaxSize()
            .padding(top = topo)
            .graphicsLayer { translationY = alturaDaFolha * entrada.posicao.value }
            .recuo(deCima, largura)
            .clip(RoundedCornerShape(topStart = Raio.folha, topEnd = Raio.folha))
            .background(Paleta.vazio)
            .nestedScroll(arraste)
            .draggable(
                rememberDraggableState { delta ->
                    if (delta < -2f && !entrada.alta && !entrada.ajustada && entrada.posicao.value <= 0f) entrada.alta = true
                    else if (!entrada.saindo) escopo.launch { entrada.posicao.snapTo((entrada.posicao.value + delta / alturaDaFolha).coerceIn(0f, 1f)) }
                },
                Orientation.Vertical,
                onDragStopped = { soltar(it) },
            )
            .seguraToques(),
    ) {
        CompositionLocalProvider(
            app.escalibur.wallet.ui.comp.LocalDentroDaFolha provides true,
            LocalAlturaDaFolha provides if (entrada.ajustada) { pedida -> entrada.alturaDoConteudo = pedida } else null,
        ) { entrada.tela() }
        // A alca, na folha que tem altura media (a que se puxa para cima).
        if (entrada.media && !entrada.ajustada) {
            Box(Modifier.align(Alignment.TopCenter).padding(top = 5.dp).size(width = 36.dp, height = 5.dp).clip(CircleShape)
                    .background(Color.White.copy(alpha = 0.3f)))
        }
    }
}

/** Dentro da folha `ajustada`: onde ela diz a altura que pede, em pixels. Nula nas outras. */
val LocalAlturaDaFolha = androidx.compose.runtime.staticCompositionLocalOf<((Float) -> Unit)?> { null }

/**
 * Uma folha aberta de dentro de uma tela (o `.sheet` do iOS), mostrada por cima de tudo com o subir e
 * o recuo do iOS. Ela fica enquanto esta composta; arrastada para baixo ou no voltar, sai deslizando
 * e chama `aoFechar`. `conteudo` recebe o `fechar`, que tambem sai deslizando.
 */
@Composable
fun FolhaDoIos(aoFechar: () -> Unit, media: Boolean = false, rolaNaMedia: Boolean = false, ajustada: Boolean = false,
               conteudo: @Composable (fechar: () -> Unit) -> Unit) {
    val atual = rememberUpdatedState(conteudo)
    val aoFecharAtual = rememberUpdatedState(aoFechar)
    val entrada = remember {
        lateinit var esta: Navegacao.Entrada
        esta = Navegacao.Entrada(Navegacao.Modo.folha, media, rolaNaMedia, ajustada) { atual.value { esta.saindo = true } }
        esta.aoSair = { aoFecharAtual.value() }
        esta
    }
    androidx.compose.runtime.DisposableEffect(Unit) {
        Navegacao.sobre.add(entrada)
        onDispose { Navegacao.remover(entrada) }
    }
}

/**
 * Como uma tela fica quando outra abre por cima: recua e escurece (empurrada), ou encolhe e
 * escurece, com os cantos redondos (folha). Sob tela cheia, fica como esta.
 */
private fun Modifier.recuo(acima: Navegacao.Entrada?, largura: Float): Modifier =
    if (acima == null || acima.modo == Navegacao.Modo.coberta) this else this
        .graphicsLayer {
            val r = 1f - acima.posicao.value
            if (acima.modo == Navegacao.Modo.empurrada) {
                translationX = -largura * 0.3f * r
            } else {
                // Na altura media, como no iOS, o de tras fica do tamanho que estava; so escurece.
                val encolhe = r * acima.subida.value
                val escala = 1f - 0.075f * encolhe
                scaleX = escala
                scaleY = escala
                shape = RoundedCornerShape((Raio.folha.value * 1.4f * encolhe).dp)
                clip = encolhe > 0f
            }
        }
        .drawWithContent {
            drawContent()
            val r = 1f - acima.posicao.value
            if (r > 0f) drawRect(Color.Black.copy(alpha = (if (acima.modo == Navegacao.Modo.empurrada) 0.22f else 0.38f) * r))
        }

/**
 * O voltar do Android para a tela do topo: o gesto da beirada leva a tela junto com o dedo, como o
 * arrastar da beirada no iPhone (a empurrada vai para a direita; a de tela cheia e a folha descem);
 * soltou antes do fim, ela volta para o lugar.
 */
@Composable
private fun VoltarDoTopo() {
    val topo = Navegacao.doTopo
    val escopo = rememberCoroutineScope()
    PredictiveBackHandler(enabled = topo != null) { gesto ->
        val entrada = Navegacao.doTopo ?: return@PredictiveBackHandler
        val alcance = if (entrada.modo == Navegacao.Modo.empurrada) 0.92f else 0.3f
        try {
            gesto.collect { evento -> entrada.posicao.snapTo(evento.progress * alcance) }
            entrada.saindo = true
        } catch (e: kotlin.coroutines.cancellation.CancellationException) {
            escopo.launch { entrada.posicao.animateTo(0f, spring(dampingRatio = 0.9f, stiffness = 500f)) }
            throw e
        }
    }
}

/** A curva do empurrar do iOS: sai rapido e assenta devagar. */
private val CurvaDoIos = androidx.compose.animation.core.CubicBezierEasing(0.2f, 0.9f, 0.25f, 1f)

/** A altura da barra de abas, sem a folga embaixo. */
val AlturaDaBarra = 62.dp

/**
 * A barra de abas do iOS 26: uma capsula de vidro flutuando sobre o conteudo, com a aba escolhida
 * marcada por um vidro mais claro que desliza ate ela. O dedo arrastado pela barra leva a marca
 * junto (ela cresce e vira uma gota de vidro); ao soltar, ela assenta na aba mais perto.
 */
@Composable
private fun BarraDeAbas(folga: Dp, modifier: Modifier = Modifier) {
    val toque = toqueDeSelecao()
    val abas: List<Triple<Aba, String, ImageVector>> = listOf(
        Triple(Aba.carteira, t("Carteira"), Icones.carteiraCheia),
        Triple(Aba.mercado, t("Mercado"), Icones.mercado),
        Triple(Aba.trocar, t("Trocar"), Icones.trocar),
        Triple(Aba.atividade, t("Atividade"), Icones.atividade),
        Triple(Aba.ajustes, t("Ajustes"), Icones.engrenagemCheia),
    )
    val escolhida = abas.indexOfFirst { it.first == Navegacao.aba }.coerceAtLeast(0)
    val escopo = rememberCoroutineScope()
    val posicao = remember { Animatable(escolhida.toFloat()) }
    val erguida = remember { Animatable(0f) }
    var arrastando by remember { mutableStateOf(false) }
    LaunchedEffect(escolhida) {
        if (!arrastando) posicao.animateTo(escolhida.toFloat(), spring(dampingRatio = 0.74f, stiffness = 380f))
    }
    BoxWithConstraints(
        modifier.padding(horizontal = 21.dp).padding(bottom = folga).fillMaxWidth().height(AlturaDaBarra)
            .shadow(22.dp, CircleShape, ambientColor = Color.Black, spotColor = Color.Black)
            .vidro(CircleShape, Vidros.barra)
            .pointerInput(abas.size) {
                val margem = 4.dp.toPx()
                val largura = (size.width - margem * 2) / abas.size
                awaitEachGesture {
                    val primeiro = awaitFirstDown()
                    val tocada = ((primeiro.position.x - margem) / largura).toInt().coerceIn(0, abas.lastIndex)
                    var moveu = false
                    arrastando = true
                    escopo.launch { erguida.animateTo(1f, spring(dampingRatio = 0.62f, stiffness = 520f)) }
                    while (true) {
                        val mudanca = awaitPointerEvent().changes.firstOrNull { it.id == primeiro.id } ?: break
                        if (!mudanca.pressed) break
                        if (!moveu && abs(mudanca.position.x - primeiro.position.x) > viewConfiguration.touchSlop) moveu = true
                        if (moveu) {
                            mudanca.consume()
                            val alvo = ((mudanca.position.x - margem) / largura - 0.5f).coerceIn(0f, abas.lastIndex.toFloat())
                            escopo.launch { posicao.animateTo(alvo, spring(dampingRatio = 0.9f, stiffness = 1400f)) }
                        }
                    }
                    val destino = if (moveu) posicao.value.roundToInt() else tocada
                    arrastando = false
                    if (abas[destino].first != Navegacao.aba) {
                        toque()
                        Navegacao.aba = abas[destino].first
                    } else if (!moveu) {
                        // A aba ja aberta, tocada de novo: volta ao comeco dela, como no iOS.
                        Navegacao.voltarAoComeco(Navegacao.aba)
                    }
                    escopo.launch { erguida.animateTo(0f, spring(dampingRatio = 0.7f, stiffness = 360f)) }
                    escopo.launch { posicao.animateTo(destino.toFloat(), spring(dampingRatio = 0.74f, stiffness = 380f)) }
                }
            },
    ) {
        val margem = 4.dp
        val largura = (maxWidth - margem * 2) / abas.size
        Box(
            Modifier.offset { IntOffset((margem + largura * posicao.value).roundToPx(), 0) }
                .padding(vertical = margem).width(largura).fillMaxHeight()
                .graphicsLayer {
                    // Erguida, a marca cresce; andando, estica no sentido do movimento.
                    val estica = (abs(posicao.velocity) * 0.035f).coerceAtMost(0.22f)
                    scaleX = 1f + 0.14f * erguida.value + estica
                    scaleY = 1f + 0.14f * erguida.value - estica * 0.35f
                }
                .vidro(CircleShape, if (erguida.value > 0.5f) Vidros.gota else Vidros.selecao),
        )
        Row(Modifier.fillMaxSize().padding(horizontal = margem)) {
            abas.forEachIndexed { indice, (aba, titulo, icone) ->
                val ativa = Navegacao.aba == aba
                val cor = if (ativa) Paleta.acento else Paleta.tinta
                Column(
                    Modifier.weight(1f).fillMaxHeight().semantics(mergeDescendants = true) {
                        role = Role.Tab
                        selected = ativa
                    },
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.Center,
                ) {
                    Icone(icone, cor, tamanho = 28.dp)
                    Text(titulo, style = TextStyle(fontFamily = Letra.familia(FontWeight.SemiBold, 10f), fontWeight = FontWeight.SemiBold, fontSize = 10.sp,
                                                   letterSpacing = Letra.espacoNatural(10f).em),
                         color = cor, maxLines = 1, modifier = Modifier.padding(top = 3.dp))
                }
            }
        }
    }
}
