package app.escalibur.wallet.ui.abertura

import android.graphics.BitmapFactory
import android.graphics.SurfaceTexture
import android.media.MediaPlayer
import android.view.Surface
import android.view.TextureView
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableDoubleStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.withFrameNanos
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.draw.scale
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.ui.App
import app.escalibur.wallet.ui.Autorizacao
import app.escalibur.wallet.ui.comp.BotaoDeCanto
import app.escalibur.wallet.ui.comp.BotaoPrimario
import app.escalibur.wallet.ui.comp.BotaoSecundario
import app.escalibur.wallet.ui.comp.BotaoTerciario
import app.escalibur.wallet.ui.comp.Faixa
import app.escalibur.wallet.ui.comp.Icone
import app.escalibur.wallet.ui.comp.Icones
import app.escalibur.wallet.ui.comp.Logos
import app.escalibur.wallet.ui.comp.LogoDaMoeda
import app.escalibur.wallet.ui.comp.SeloDaCarteira
import app.escalibur.wallet.ui.comp.movimentoReduzido
import app.escalibur.wallet.ui.comp.TipoDeFaixa
import app.escalibur.wallet.ui.legal.DocumentoLegal
import app.escalibur.wallet.ui.legal.FolhaLegal
import app.escalibur.wallet.ui.pin.AlternarTipoDoPin
import app.escalibur.wallet.ui.pin.EntradaDoPin
import app.escalibur.wallet.ui.pin.TelaDoPin
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import app.escalibur.wallet.nucleo.FalhaDoNucleo
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.json.JSONObject
import java.security.MessageDigest
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.pow
import kotlin.math.sin

/** Boas-vindas, o tour e o primeiro PIN. O PIN vem antes de a frase existir; o tour, antes do PIN. */
@Composable
fun FluxoDeAbertura(aparelhoComBloqueio: Boolean) {
    var passo by remember { mutableIntStateOf(0) } // 0 boas-vindas, 1 tour, 2 escolher, 3 repetir
    var paginaDoTour by remember { mutableIntStateOf(0) }
    val entrada = remember { EntradaDoPin(setOf(6)) }
    var primeiro by remember { mutableStateOf<ByteArray?>(null) }
    var trabalhando by remember { mutableStateOf(false) }
    // A tela que sai leva o primeiro PIN zerado (05/11/2026). Os digitos de cada passo zeram ao sair do app.
    androidx.compose.runtime.DisposableEffect(Unit) { onDispose { primeiro?.fill(0) } }
    var documento by remember { mutableStateOf<DocumentoLegal?>(null) }
    val escopo = rememberCoroutineScope()

    BackHandler(enabled = passo > 0 && !trabalhando) {
        when (passo) {
            3 -> { primeiro?.fill(0); primeiro = null; entrada.limpar(); passo = 2 }
            2 -> { entrada.limpar(); paginaDoTour = 1; passo = 1 }
            else -> passo = 0
        }
    }

    AnimatedContent(passo.coerceAtMost(2), transitionSpec = { fadeIn(tween(150)) togetherWith fadeOut(tween(150)) }, label = "abertura") { tela ->
        when (tela) {
            0 -> BoasVindas(aparelhoComBloqueio, aoComecar = { paginaDoTour = 0; passo = 1 }, aoAbrirDocumento = { documento = it })
            1 -> Tour(paginaDoTour) { passo = 2 }
            else -> {
                val quatro = entrada.tamanho == 4
                val textoDeSeis = t("Seis dígitos para destravar o app e confirmar envios quando a biometria falhar. Não use o PIN da tela do celular: quem rouba o celular geralmente já viu esse código.")
                val textoDeQuatro = t("Quatro dígitos para destravar o app e confirmar envios quando a biometria falhar. São mais fáceis de adivinhar que seis. Não use o PIN da tela do celular: quem rouba o celular geralmente já viu esse código.")
                // O codigo com letras e numeros, opcional (07/12/2026): a recomendacao para saldo alto, sem barrar o curto.
                val textoDoCodigo = t("Letras e números para destravar o app e confirmar envios quando a biometria falhar.") + "\n" +
                    t("Para saldo alto, use 10 caracteres ou mais.")
                Box {
                    TelaDoPin(
                        titulo = when {
                            entrada.codigo -> if (passo == 2) t("Escolha um código") else t("Repita o código")
                            else -> if (passo == 2) t("Escolha um PIN") else t("Repita o PIN")
                        },
                        subtitulo = when {
                            entrada.codigo -> if (passo == 2) textoDoCodigo else t("O mesmo código.")
                            passo == 2 -> if (quatro) textoDeQuatro else textoDeSeis
                            else -> if (quatro) t("Os mesmos quatro dígitos.") else t("Os mesmos seis dígitos.")
                        },
                        reservaDoSubtitulo = textoDeQuatro,
                        entrada = entrada,
                        trabalhando = trabalhando,
                        aoCompletar = {
                            if (passo == 2) {
                                primeiro = entrada.tirar()
                                passo = 3
                            } else {
                                val segundo = entrada.tirar()
                                val pin = primeiro
                                primeiro = null
                                val iguais = pin != null && MessageDigest.isEqual(pin, segundo)
                                segundo.fill(0)
                                if (!iguais || pin == null) {
                                    pin?.fill(0)
                                    entrada.falhar(t("Os dois não conferem. Escolha de novo."))
                                    passo = 2
                                } else {
                                    trabalhando = true
                                    escopo.launch {
                                        try {
                                            App.aplicar(Api.comSegredo("sessao.cadastrarPIN", JSONObject(), pin))
                                        } catch (falha: FalhaDoNucleo) {
                                            // A recusa conhecida primeiro (o PIN curto neste celular, por exemplo), como no iOS.
                                            entrada.falhar(Autorizacao.mensagemDeRecusa(falha) ?: t("Não foi possível guardar o PIN neste celular."))
                                            passo = 2
                                        } finally {
                                            trabalhando = false
                                        }
                                    }
                                }
                            }
                        },
                    ) {
                        // So ao escolher; ao repetir, o lugar fica reservado e o teclado nao se mexe.
                        AlternarTipoDoPin(
                            entrada, ofereceQuatro = app.escalibur.wallet.nucleo.Cofre.strongBoxConhecido() == 1, ligado = passo == 2,
                            modifier = Modifier.alpha(if (passo == 2) 1f else 0f),
                        )
                        Text(
                            t("O PIN não recupera a carteira. Se você esquecer o PIN, a senha da carteira traz tudo de volta."),
                            style = estilo(Tipo.nota), color = Paleta.tintaApagada, textAlign = TextAlign.Center,
                            modifier = Modifier.padding(horizontal = Espaco.xl),
                        )
                    }
                    BotaoDeCanto(Icones.voltar, t("Voltar"), Modifier.statusBarsPadding().padding(start = Espaco.xs), ligado = !trabalhando) {
                        if (passo == 3) { primeiro?.fill(0); primeiro = null; entrada.limpar(); passo = 2 } else { entrada.limpar(); paginaDoTour = 1; passo = 1 }
                    }
                }
            }
        }
    }
    documento?.let { FolhaLegal(it) { documento = null } }
}

@Composable
private fun BoasVindas(aparelhoComBloqueio: Boolean, aoComecar: () -> Unit, aoAbrirDocumento: (DocumentoLegal) -> Unit) {
    Column(Modifier.fillMaxSize().background(Paleta.vazio).navigationBarsPadding().padding(bottom = Espaco.lg)) {
        Box(Modifier.fillMaxWidth().weight(1f).heightIn(min = 220.dp)) {
            HeroiDaAbertura(
                Modifier.fillMaxSize()
                    .graphicsLayer { compositingStrategy = CompositingStrategy.Offscreen }
                    .drawWithContent {
                        drawContent()
                        drawRect(
                            Brush.verticalGradient(
                                0f to Color.Black, 0.62f to Color.Black, 0.84f to Color.Black.copy(alpha = 0.45f), 1f to Color.Transparent,
                            ),
                            blendMode = BlendMode.DstIn,
                        )
                    }
            )
        }
        val contextoDoRoot = androidx.compose.ui.platform.LocalContext.current
        // O aviso de integridade do app inteiro, conferido de novo a cada volta e antes de cada credencial (Integridade).
        LaunchedEffect(Unit) { app.escalibur.wallet.ui.Integridade.conferir(contextoDoRoot) }
        LifecycleEventEffect(Lifecycle.Event.ON_RESUME) { app.escalibur.wallet.ui.Integridade.conferir(contextoDoRoot) }
        val comRoot = app.escalibur.wallet.ui.Integridade.suspeita
        Column(Modifier.padding(horizontal = Espaco.margem), horizontalAlignment = Alignment.CenterHorizontally) {
            Text(t("Só você pode"), style = estilo(Tipo.heroi), color = Paleta.tinta, textAlign = TextAlign.Center, modifier = Modifier.padding(top = Espaco.lg))
            Text(
                t("As chaves ficam criptografadas só neste celular. Se você perder a senha da carteira, a Escalibur não tem como ajudar a recuperá-la."),
                style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center, modifier = Modifier.padding(top = Espaco.sm),
            )
            if (comRoot) {
                Faixa(TipoDeFaixa.cautela, t("Este celular parece ter root"), mensagem = t("Com root, outros apps podem ler o que este app guarda."),
                      modifier = Modifier.padding(top = Espaco.md))
            }
            if (!aparelhoComBloqueio) {
                Faixa(
                    TipoDeFaixa.falha, t("Este celular não tem bloqueio de tela"),
                    mensagem = t("Configure um PIN, padrão ou senha na tela de bloqueio do celular. Sem ele, o Android não protege as chaves da carteira."),
                    modifier = Modifier.padding(top = Espaco.md),
                )
            }
            BotaoPrimario(t("Começar"), Modifier.padding(top = Espaco.lg), ligado = aparelhoComBloqueio, acao = aoComecar)
            AceiteDosDocumentos(aoAbrirDocumento)
        }
    }
}

/** "Ao continuar, voce aceita os Termos de uso e a Politica de privacidade", com os dois links. */
@Composable
private fun AceiteDosDocumentos(aoAbrir: (DocumentoLegal) -> Unit) {
    val termos = t("Termos de uso")
    val privacidade = t("Política de privacidade")
    val modelo = t("Ao continuar, você aceita os [Termos de uso](escalibur-doc:termos)\ne a [Política de privacidade](escalibur-doc:privacidade).")
    val texto = androidx.compose.ui.text.buildAnnotatedString {
        val link = Regex("\\[([^\\]]+)]\\(escalibur-doc:([a-z]+)\\)")
        var posicao = 0
        for (achado in link.findAll(modelo)) {
            append(modelo.substring(posicao, achado.range.first))
            val documento = if (achado.groupValues[2] == "termos") DocumentoLegal.termos else DocumentoLegal.privacidade
            pushLink(androidx.compose.ui.text.LinkAnnotation.Clickable(documento.name, androidx.compose.ui.text.TextLinkStyles(
                androidx.compose.ui.text.SpanStyle(color = Paleta.tintaSuave, textDecoration = androidx.compose.ui.text.style.TextDecoration.Underline)
            )) { aoAbrir(documento) })
            append(achado.groupValues[1])
            pop()
            posicao = achado.range.last + 1
        }
        append(modelo.substring(posicao))
        if (posicao == 0 && termos.isEmpty() && privacidade.isEmpty()) append("")
    }
    Text(texto, style = estilo(Tipo.nota), color = Paleta.tintaApagada, textAlign = TextAlign.Center, modifier = Modifier.padding(top = Espaco.sm))
}

/**
 * A abertura: a espada cravada no pico, com as moedas vindo dos dois lados, em loop e sem som. O
 * primeiro quadro fica embaixo do video, para nao piscar preto enquanto ele carrega.
 */
@Composable
fun HeroiDaAbertura(modifier: Modifier = Modifier) {
    val contexto = LocalContext.current
    val quadro = remember {
        runCatching { contexto.assets.open("abertura/abertura-espada.jpg").use { BitmapFactory.decodeStream(it)?.asImageBitmap() } }.getOrNull()
    }
    val semMovimento = remember {
        android.provider.Settings.Global.getFloat(contexto.contentResolver, android.provider.Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f
    }
    Box(modifier.clip(androidx.compose.ui.graphics.RectangleShape)) {
        if (quadro != null) Image(quadro, null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
        if (!semMovimento) VideoEmLoop("abertura/abertura-espada.mp4", Modifier.fillMaxSize())
    }
}

/**
 * Um video mudo em loop, preenchendo o espaco e cortando o que sobra, centrado. Toca quando a superficie aparece e quando o
 * app volta para a frente; solta o jogador ao sair; e refaz o que parou de desenhar (`VideoDaAbertura`).
 */
@Composable
private fun VideoEmLoop(arquivo: String, modifier: Modifier) {
    val contexto = LocalContext.current
    val video = remember { VideoDaAbertura(contexto.applicationContext, arquivo) }
    DisposableEffect(Unit) { onDispose { video.liberar() } }
    // Ja na frente quando entra na tela, o ON_RESUME chega na hora (o observador recebe o estado de agora).
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) { video.naFrente() }
    LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) { video.foiParaTras() }
    // O vigia: tocando e sem quadro novo por uma volta inteira, o video parou (um erro do decodificador nao avisa ninguem).
    LaunchedEffect(video) {
        while (true) {
            kotlinx.coroutines.delay(VideoDaAbertura.VIGIA_MS)
            video.conferir()
        }
    }
    BoxWithConstraints(modifier) {
        AndroidView(
            factory = { ctx -> TextureView(ctx).apply { isOpaque = false; surfaceTextureListener = video.ouvinte(this) } },
            modifier = Modifier.fillMaxSize(),
        )
    }
}

/**
 * O jogador do video da abertura, como o `LoopingVideo` do iOS (29/11/2026). Antes, a superficie que o Android refazia (a
 * volta do fundo, a tela recriada) chamava `setDataSource` de novo num jogador ja preparado: a excecao era engolida, o
 * jogador ficava preso a superficie que ja tinha saido, e o video parava ate reabrir a tela; e com o app no fundo o jogador
 * seguia tocando. Agora o jogador vive so com o app na frente e uma superficie na tela: sair (ou a superficie sumir) o solta,
 * e voltar monta outro, do primeiro quadro, o mesmo da imagem parada por baixo. O jogador que para de desenhar e refeito uma
 * vez, e de novo so depois de voltar a desenhar ou de o app voltar para a frente. Do MediaPlayer, so os metodos que a regra
 * do bytecode deixa (tools/verificar.sh): nada de pause, isPlaying nem ouvinte de erro.
 */
private class VideoDaAbertura(private val contexto: android.content.Context, private val arquivo: String) {
    companion object {
        /** De quanto em quanto tempo o vigia confere se o video anda. */
        const val VIGIA_MS = 2_000L
    }

    private var jogador: MediaPlayer? = null
    private var superficie: Surface? = null
    private var vista: TextureView? = null
    private var preparado = false
    private var tocando = false
    private var tocandoDesde = 0L
    private var frente = false
    private var liberado = false
    private var larguraDoVideo = 0
    private var alturaDoVideo = 0
    /** Quadros desenhados desde a ultima conferencia do vigia. */
    private var quadros = 0
    /** Ja refez uma vez sem voltar a desenhar: o proximo defeito espera a volta para a frente. */
    private var refeitoSemDesenhar = false

    fun ouvinte(alvo: TextureView) = object : TextureView.SurfaceTextureListener {
        override fun onSurfaceTextureAvailable(textura: SurfaceTexture, largura: Int, altura: Int) {
            vista = alvo
            superficie?.release()
            superficie = Surface(textura)
            val atual = jogador
            if (atual == null) montar() else {
                runCatching { atual.setSurface(superficie) }
                tocar()
            }
        }
        override fun onSurfaceTextureSizeChanged(textura: SurfaceTexture, largura: Int, altura: Int) {
            ajustar(alvo, larguraDoVideo, alturaDoVideo)
        }
        override fun onSurfaceTextureDestroyed(textura: SurfaceTexture): Boolean {
            // A superficie saiu: o jogador vai junto, e a proxima monta outro.
            soltar()
            superficie?.release()
            superficie = null
            return true
        }
        override fun onSurfaceTextureUpdated(textura: SurfaceTexture) {
            quadros++
            refeitoSemDesenhar = false
        }
    }

    fun naFrente() {
        frente = true
        refeitoSemDesenhar = false
        if (jogador == null) montar() else tocar()
    }

    fun foiParaTras() {
        frente = false
        soltar()
    }

    fun liberar() {
        liberado = true
        soltar()
        superficie?.release()
        superficie = null
        vista = null
    }

    /** O vigia: tocando ha mais de uma volta e sem quadro novo desde a ultima, refaz. */
    fun conferir() {
        val parado = frente && tocando && quadros == 0 &&
            android.os.SystemClock.elapsedRealtime() - tocandoDesde >= VIGIA_MS
        quadros = 0
        if (parado) refazer()
    }

    private fun tocar() {
        val atual = jogador ?: return
        if (!preparado || !frente || superficie == null || tocando || liberado) return
        runCatching {
            atual.start()
            tocando = true
            tocandoDesde = android.os.SystemClock.elapsedRealtime()
            quadros = 0
        }.onFailure { refazer() }
    }

    private fun montar() {
        val saida = superficie ?: return
        if (liberado || !frente || jogador != null) return
        preparado = false
        tocando = false
        val novo = MediaPlayer()
        jogador = novo
        runCatching {
            contexto.assets.openFd(arquivo).use { descritor -> novo.setDataSource(descritor.fileDescriptor, descritor.startOffset, descritor.length) }
            novo.setSurface(saida)
            novo.isLooping = true
            novo.setVolume(0f, 0f)
            novo.setOnVideoSizeChangedListener { _, w, h ->
                larguraDoVideo = w
                alturaDoVideo = h
                vista?.let { ajustar(it, w, h) }
            }
            novo.setOnPreparedListener { if (jogador === it) { preparado = true; tocar() } }
            novo.prepareAsync()
        }.onFailure { refazer() }
    }

    private fun soltar() {
        jogador?.let {
            runCatching { it.stop() }
            runCatching { it.release() }
        }
        jogador = null
        preparado = false
        tocando = false
    }

    /** Solta o jogador que parou e monta outro, uma vez (ver `refeitoSemDesenhar`). */
    private fun refazer() {
        soltar()
        if (liberado || refeitoSemDesenhar) return
        refeitoSemDesenhar = true
        montar()
    }
}

/** Preenche a vista com o video sem distorcer: escala para cobrir e corta o que sobra. */
private fun ajustar(vista: TextureView, larguraDoVideo: Int, alturaDoVideo: Int) {
    if (larguraDoVideo == 0 || alturaDoVideo == 0 || vista.width == 0 || vista.height == 0) return
    val proporcaoDaVista = vista.width.toFloat() / vista.height
    val proporcaoDoVideo = larguraDoVideo.toFloat() / alturaDoVideo
    val matriz = android.graphics.Matrix()
    if (proporcaoDoVideo > proporcaoDaVista) {
        matriz.setScale(proporcaoDoVideo / proporcaoDaVista, 1f, vista.width / 2f, vista.height / 2f)
    } else {
        matriz.setScale(1f, proporcaoDaVista / proporcaoDoVideo, vista.width / 2f, vista.height / 2f)
    }
    vista.setTransform(matriz)
}

/** O que a Escalibur e, em dois passos com uma cena cada. */
@Composable
private fun Tour(paginaInicial: Int, aoTerminar: () -> Unit) {
    val paginas = 2
    val estado = rememberPagerState(initialPage = paginaInicial) { paginas }
    val escopo = rememberCoroutineScope()
    // Os quadros de frente da moeda ja lidos quando a segunda pagina chega (o `preload` do iOS).
    val contexto = LocalContext.current
    LaunchedEffect(Unit) { QuadrosDaMoeda.adiantar(contexto) }
    Column(Modifier.fillMaxSize().background(Paleta.vazio).statusBarsPadding().navigationBarsPadding()) {
        Row(Modifier.fillMaxWidth().padding(horizontal = Espaco.margem), horizontalArrangement = Arrangement.End) {
            BotaoTerciario(t("Pular"), Modifier.alpha(if (estado.currentPage < paginas - 1) 1f else 0f)) {
                if (estado.currentPage < paginas - 1) aoTerminar()
            }
        }
        HorizontalPager(estado, Modifier.weight(1f)) { pagina ->
            if (pagina == 0) {
                PaginaDoTour(
                    t("Uma chave para todas as suas moedas"),
                    t("Bitcoin, Ethereum, Solana e as maiores moedas do mundo, com a chave criada e guardada neste celular. Envie, receba e troque entre redes, com a taxa à vista antes de assinar."),
                ) { CenaDasRedes(ativa = estado.currentPage == 0) }
            } else {
                PaginaDoTour(
                    t("Você no controle"),
                    t("Antes de cada envio, você vê o que sai e para onde, e confirma com a sua biometria ou PIN. O código é publicado para auditoria: qualquer pessoa pode conferir."),
                ) { CenaDaAssinatura(ativa = estado.currentPage == 1) }
            }
        }
        MarcasDePagina(paginas, estado.currentPage, Modifier.align(Alignment.CenterHorizontally).padding(vertical = Espaco.md))
        BotaoPrimario(t("Continuar"), Modifier.padding(horizontal = Espaco.margem).padding(bottom = Espaco.xs)) {
            if (estado.currentPage < paginas - 1) escopo.launch { estado.animateScrollToPage(estado.currentPage + 1) } else aoTerminar()
        }
    }
}

@Composable
private fun PaginaDoTour(titulo: String, texto: String, cena: @Composable () -> Unit) {
    Column(Modifier.fillMaxSize().padding(horizontal = Espaco.margem), horizontalAlignment = Alignment.CenterHorizontally) {
        Box(Modifier.fillMaxWidth().weight(1f), contentAlignment = Alignment.Center) { cena() }
        Column(
            Modifier.fillMaxWidth().heightIn(min = 196.dp).padding(top = Espaco.lg),
            horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(Espaco.sm),
        ) {
            Text(titulo, style = estilo(Tipo.heroi), color = Paleta.tinta, textAlign = TextAlign.Center)
            Text(texto, style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center)
        }
    }
}

@Composable
private fun MarcasDePagina(total: Int, atual: Int, modifier: Modifier = Modifier) {
    Row(modifier, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        repeat(total) { indice ->
            val largura by animateDpAsState(if (indice == atual) 22.dp else 8.dp, spring(dampingRatio = 0.85f), label = "marca")
            Box(Modifier.width(largura).height(8.dp).clip(CircleShape).background(if (indice == atual) Paleta.acento else Paleta.bordaForte))
        }
    }
}

/** O selo da carteira no centro e as moedas em duas orbitas, em sentidos contrarios. */
@Composable
private fun CenaDasRedes(ativa: Boolean) {
    val dentro = listOf("bitcoin", "ethereum", "solana", "tether", "ripple", "usd-coin")
    val fora = listOf("binancecoin", "the-open-network", "tron", "cardano", "polkadot", "avalanche-2", "dogecoin", "sui", "stellar", "near")
    var mostradas by remember { mutableIntStateOf(0) }
    LaunchedEffect(ativa) {
        if (!ativa) return@LaunchedEffect
        mostradas = 0
        delay(200)
        repeat(dentro.size + fora.size) {
            mostradas++
            delay(70)
        }
    }
    val giro = rememberInfiniteTransition(label = "orbitas")
    val tempo by giro.animateFloat(0f, (2 * PI * 25).toFloat(), infiniteRepeatable(tween(157_000, easing = LinearEasing)), label = "tempo")
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val lado = minOf(maxWidth, maxHeight)
        val raioDentro = lado * 0.25f
        val raioFora = lado * 0.42f
        Canvas(Modifier.fillMaxSize()) {
            val centro = Offset(size.width / 2, size.height / 2)
            drawCircle(Paleta.bordaForte, raioDentro.toPx(), centro, style = Stroke(1.dp.toPx()))
            drawCircle(Paleta.borda, raioFora.toPx(), centro, style = Stroke(1.dp.toPx(), pathEffect = PathEffect.dashPathEffect(floatArrayOf(2.dp.toPx(), 6.dp.toPx()))))
        }
        fun posicao(angulo: Double, raio: androidx.compose.ui.unit.Dp, tamanho: androidx.compose.ui.unit.Dp) =
            Modifier.offset(maxWidth / 2 + raio * cos(angulo).toFloat() - tamanho / 2, maxHeight / 2 + raio * sin(angulo).toFloat() - tamanho / 2)
        dentro.forEachIndexed { indice, id ->
            val angulo = indice.toDouble() / dentro.size * 2 * PI + tempo * 0.16
            MoedaQueEntra(id, lado * 0.14f, mostradas > indice, posicao(angulo, raioDentro, lado * 0.14f))
        }
        fora.forEachIndexed { indice, id ->
            val angulo = indice.toDouble() / fora.size * 2 * PI + 0.3 - tempo * 0.1
            MoedaQueEntra(id, lado * 0.105f, mostradas > dentro.size + indice, posicao(angulo, raioFora, lado * 0.105f))
        }
        SeloDaCarteira(lado * 0.2f, modifier = Modifier.align(Alignment.Center).scale(if (mostradas > 0) 1f else 0.8f))
    }
}

@Composable
private fun MoedaQueEntra(id: String, tamanho: androidx.compose.ui.unit.Dp, visivel: Boolean, modifier: Modifier) {
    val escala = remember { Animatable(0.2f) }
    LaunchedEffect(visivel) { escala.animateTo(if (visivel) 1f else 0.2f, spring(dampingRatio = 0.62f, stiffness = 220f)) }
    LogoDaMoeda(id, tamanho = tamanho, modifier = modifier.graphicsLayer { scaleX = escala.value; scaleY = escala.value; alpha = if (visivel) 1f else 0f })
}

/**
 * A moeda de Bitcoin em 3D, a mesma do iOS (`MoedaEmTresD`), gira devagar, esperando; a biometria
 * procura e confirma; a moeda da um giro rapido e para de frente. E o dono gira com o dedo, como no
 * iOS: arrastando ela acompanha, ao soltar segue no embalo e para de frente, e um toque da uma volta.
 */
@Composable
private fun CenaDaAssinatura(ativa: Boolean) {
    val parado = movimentoReduzido()
    var confirmado by remember { mutableStateOf(false) }
    var procurando by remember { mutableStateOf(false) }
    // Os tempos em `System.nanoTime`: o comeco da cena, o instante do quadro e a confirmacao, em segundos.
    var inicio by remember { mutableStateOf<Long?>(null) }
    var agora by remember { mutableLongStateOf(System.nanoTime()) }
    var confirmadoEm by remember { mutableStateOf<Double?>(null) }
    var arraste by remember { mutableDoubleStateOf(0.0) }
    var solta by remember { mutableStateOf<SoltaDaMoeda?>(null) }
    LaunchedEffect(ativa, parado) {
        if (!ativa) return@LaunchedEffect
        if (parado) {
            // Com as animacoes desligadas, so o estado final, de frente.
            confirmadoEm = 0.0
            procurando = false
            confirmado = true
            return@LaunchedEffect
        }
        val comeco = System.nanoTime()
        inicio = comeco
        agora = comeco
        confirmadoEm = null
        confirmado = false
        procurando = false
        launch { while (true) withFrameNanos { agora = System.nanoTime() } }
        delay(1300)
        procurando = true
        delay(1500)
        confirmadoEm = (System.nanoTime() - comeco) / 1e9
        confirmado = true
    }
    val t = if (parado) 10.0 else inicio?.let { ((agora - it) / 1e9).coerceAtLeast(0.0) } ?: 0.0
    val angulo = anguloDaAssinatura(t, confirmadoEm) + GiroDaMoeda.daMao(solta, agora) + arraste
    val entrada = (1 - (1 - (t / 0.6).coerceIn(0.0, 1.0)).pow(3)).toFloat()
    val balanco = (4 * sin(t * 1.6)).toFloat()
    Column(Modifier.fillMaxSize().padding(horizontal = Espaco.lg), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center) {
        MoedaEmTresD(
            angulo, entrada, balanco,
            Modifier.fillMaxWidth().height(200.dp)
                .pointerInput(Unit) {
                    detectTapGestures {
                        val instante = System.nanoTime()
                        solta = GiroDaMoeda.soltar(GiroDaMoeda.daMao(solta, instante), 2 * PI, instante)
                    }
                }
                .pointerInput(Unit) {
                    val rastro = VelocityTracker()
                    var andado = 0f
                    fun soltar(velocidade: Float) {
                        // O embalo como o do iOS: o que o dedo andaria desacelerando (0,998 por ms).
                        val embalo = velocidade / density * 0.998f / (1 - 0.998f) / 1000f / GiroDaMoeda.DP_POR_RADIANO
                        val instante = System.nanoTime()
                        val de = GiroDaMoeda.daMao(solta, instante) + arraste
                        arraste = 0.0
                        solta = GiroDaMoeda.soltar(de, embalo.toDouble(), instante)
                    }
                    detectHorizontalDragGestures(
                        onDragStart = {
                            rastro.resetTracking()
                            andado = 0f
                        },
                        onDragEnd = { soltar(rastro.calculateVelocity().x) },
                        onDragCancel = { soltar(0f) },
                    ) { mudanca, delta ->
                        mudanca.consume()
                        rastro.addPosition(mudanca.uptimeMillis, mudanca.position)
                        andado += delta
                        arraste = (andado / density / GiroDaMoeda.DP_POR_RADIANO).toDouble()
                    }
                },
        )
        Spacer(Modifier.height(Espaco.lg))
        Column(Modifier.alpha(if (procurando || confirmado) 1f else 0f), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(Espaco.sm)) {
            val volta = rememberInfiniteTransition(label = "procura")
            val rotacao by volta.animateFloat(0f, 360f, infiniteRepeatable(tween(900, easing = LinearEasing)), label = "rotacao")
            Box(Modifier.size(68.dp), contentAlignment = Alignment.Center) {
                Canvas(Modifier.fillMaxSize()) {
                    drawCircle(if (confirmado) Paleta.acento else Paleta.bordaForte, style = Stroke(2.dp.toPx()))
                    if (!confirmado) {
                        drawArc(Paleta.acento, rotacao, 79f, false, style = Stroke(2.5.dp.toPx(), cap = androidx.compose.ui.graphics.StrokeCap.Round))
                    }
                }
                Icone(if (confirmado) Icones.visto else Icones.digital, Paleta.tinta, tamanho = 30.dp)
            }
            Text(
                if (confirmado) t("Assinado neste celular") else t("Confirme com a biometria"),
                style = estilo(Tipo.nota), color = if (confirmado) Paleta.tinta else Paleta.tintaSuave,
            )
        }
    }
}

/** O angulo da moeda (o `SignScene.angle` do iOS): giro lento ate a confirmacao; depois, um giro rapido que para de frente. */
private fun anguloDaAssinatura(t: Double, confirmadoEm: Double?): Double {
    val lento = { tempo: Double -> tempo / 3.4 * 2 * PI }
    confirmadoEm ?: return lento(t)
    if (confirmadoEm == 0.0) return 0.0
    val de = lento(confirmadoEm)
    val ate = (floor(de / (2 * PI)) + 2) * 2 * PI
    val p = ((t - confirmadoEm) / 1.1).coerceIn(0.0, 1.0)
    return de + (ate - de) * (1 - (1 - p).pow(3))
}

/** Oferecer a biometria, depois do PIN e antes da primeira carteira. */
@Composable
fun OfertaDeBiometria(aoTerminar: () -> Unit) {
    var pedindoPin by remember { mutableStateOf(false) }
    val entrada = remember { EntradaDoPin(App.estado.pinDigitos) }
    var trabalhando by remember { mutableStateOf(false) }
    val escopo = rememberCoroutineScope()
    if (pedindoPin) {
        BackHandler { entrada.limpar(); pedindoPin = false }
        TelaDoPin(
            titulo = t("Confirme com o PIN"), subtitulo = t("Para ligar a biometria nesta carteira."), entrada = entrada, trabalhando = trabalhando,
            aoCompletar = {
                val pin = entrada.tirar()
                trabalhando = true
                escopo.launch {
                    try {
                        App.aplicar(Api.comSegredo("sessao.ligarBiometria", JSONObject().put("motivo", t("Confirme a biometria para ligar")), pin))
                        aoTerminar()
                    } catch (falha: FalhaDoNucleo) {
                        entrada.falhar(
                            when (falha.codigo) {
                                "cofre.pinErrado" -> t("PIN incorreto.")
                                "cofre.espera" -> t("Tentativas demais. Tente de novo em %@.", app.escalibur.wallet.ui.Formato.duracao(falha.segundos))
                                "cofre.cancelled" -> t("A biometria não confirmou. Ela continua desligada; você pode ligar depois nos Ajustes.")
                                else -> t("Não foi possível ligar a biometria agora.")
                            }
                        )
                    } finally {
                        trabalhando = false
                    }
                }
            },
        ) {
            BotaoTerciario(t("Voltar")) { entrada.limpar(); pedindoPin = false }
        }
    } else {
        Column(
            Modifier.fillMaxSize().background(Paleta.vazio).statusBarsPadding().navigationBarsPadding().padding(horizontal = Espaco.margem).padding(bottom = Espaco.xs),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Spacer(Modifier.weight(1f))
            Box(Modifier.size(96.dp).clip(CircleShape).background(Paleta.trilho), contentAlignment = Alignment.Center) {
                Icone(Icones.digital, Paleta.tinta, tamanho = 46.dp)
            }
            Text(t("Destravar com a biometria"), style = estilo(Tipo.titulo), color = Paleta.tinta, textAlign = TextAlign.Center, modifier = Modifier.padding(top = Espaco.lg))
            Text(
                t("Destrava o app e confirma envios em 1 segundo. Se a biometria falhar, o PIN vale."),
                style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center, modifier = Modifier.padding(top = Espaco.sm),
            )
            Spacer(Modifier.weight(1f))
            BotaoPrimario(t("Usar a biometria")) { pedindoPin = true }
            BotaoSecundario(t("Agora não"), Modifier.padding(top = Espaco.sm), acao = aoTerminar)
        }
    }
}
