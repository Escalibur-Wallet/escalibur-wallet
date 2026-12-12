package app.escalibur.wallet.ui.calculadora

import android.app.Activity
import android.app.ActivityManager
import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.SystemClock
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.PressInteraction
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.rotate
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import app.escalibur.wallet.R
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.nucleo.FalhaDoNucleo
import app.escalibur.wallet.ui.App
import app.escalibur.wallet.ui.Autorizacao
import app.escalibur.wallet.ui.comp.BotaoSecundario
import app.escalibur.wallet.ui.comp.Icone
import app.escalibur.wallet.ui.comp.Icones
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Letra
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Raio
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.json.JSONObject
import java.io.File
import java.lang.ref.WeakReference
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.pow
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * O modo calculadora visto pelo app Android (o `CalculatorMode` do iOS): os quatro icones, o espelho do estado e o que fica
 * calado enquanto ele esta ligado.
 *
 * O estado de verdade mora no cofre (a marca `calc.modo`, item do Keystore na pasta sem backup), que o nucleo le sem a chave
 * raiz e conta no estado ("calculadora"). O espelho e a escolha do icone, um arquivo com o nome dele na mesma pasta sem
 * backup, que o app le a qualquer hora, antes de o nucleo carregar e no trabalho de fundo. Os dois concordam: ligar grava a
 * marca e so entao a escolha (sem o icone, a marca sai pelo recibo); desligar tira a marca e depois a escolha. Se discordarem,
 * vale a calculadora.
 *
 * O icone do lancador e um `activity-alias` (Escalibur e as quatro calculadoras). O novo e ligado na hora; o antigo sai so
 * quando o dono deixa o app (`aplicarAoSair`): desligar o alias de onde a tarefa abriu pode fechar o app na frente dele. Sempre
 * o que fica antes do que sai: nunca um instante sem icone, que deixaria o dono sem como abrir o app.
 */
object ModoCalculadora {
    /** Os quatro icones que o dono escolhe, com as cores do iOS (ESPECIFICACAO.md §2). A Laranja e a padrao. */
    enum class Icone(
        val alias: String, val chave: String, val fundo: Color, val borda: Color, val tecla: Color, val acento: Color,
        val glifo: Color, val sobreAcento: Color, val mipmap: Int,
    ) {
        laranja("CalcLaranja", "Laranja", Color(0xFF1E1E1E), Color(0xFF121212), Color(0xFF404040), Color(0xFFFF7A00), Color.White, Color.White, R.mipmap.ic_calc_laranja),
        azul("CalcAzul", "Azul", Color(0xFF1E1E1E), Color(0xFF121212), Color(0xFF404040), Color(0xFF2F7BFF), Color.White, Color.White, R.mipmap.ic_calc_azul),
        grafite("CalcGrafite", "Grafite", Color(0xFF1E1E1E), Color(0xFF121212), Color(0xFF404040), Color(0xFFF2F2F2), Color.White, Color(0xFF1E1E1E), R.mipmap.ic_calc_grafite),
        claro("CalcClaro", "Claro", Color(0xFFF7F7F8), Color(0xFFE4E4E8), Color(0xFFE1E1E6), Color(0xFF2F7BFF), Color(0xFF1E1E1E), Color.White, R.mipmap.ic_calc_claro);

        val nome: String get() = t(chave)
    }

    /** O alias do icone de sempre, ligado de fabrica no manifesto. */
    private const val ESCALIBUR = "Escalibur"
    private val aliases = listOf(ESCALIBUR) + Icone.entries.map { it.alias }

    private lateinit var aplicativo: Context
    private var atividade: WeakReference<Activity>? = null

    /** A escolha do dono, o espelho da marca. Nulo: o modo desligado (ou so a marca, que tambem liga). */
    var escolhido by mutableStateOf<Icone?>(null)
        private set

    fun iniciar(contexto: Context) {
        aplicativo = contexto.applicationContext
        escolhido = lerEscolha(aplicativo)
    }

    private fun arquivo(contexto: Context) = File(contexto.noBackupFilesDir, "calculadora.icone")

    private fun lerEscolha(contexto: Context): Icone? = runCatching {
        val nome = arquivo(contexto).takeIf { it.exists() }?.readText()?.trim() ?: return null
        Icone.entries.firstOrNull { it.alias == nome } ?: Icone.laranja
    }.getOrElse { Icone.laranja }

    /** O modo ligado: a marca do cofre ou a escolha do icone. Na duvida entre os dois, a calculadora. */
    val ligado: Boolean get() = App.estado.calculadora == "ligado" || escolhido != null

    /** A calculadora na tela: o modo ligado e a carteira travada. A atualizacao e o resto esperam o destravar. */
    val travada: Boolean get() = ligado && App.estado.fase != "unlocked"

    /** O icone de agora, para desenhar (o "=" e as telas). */
    val icone: Icone get() = escolhido ?: Icone.laranja

    /**
     * A guarda dos avisos no Kotlin, sem o estado do app (o trabalho de fundo pode nunca ter aberto a tela): a escolha do icone,
     * lida do arquivo. O nucleo confere a marca do cofre de novo antes de cada conferencia, e qualquer uma das duas cala.
     */
    fun calaAvisos(contexto: Context): Boolean = runCatching { arquivo(contexto).exists() }.getOrDefault(true)

    /** Ao abrir: o nucleo fica sabendo do espelho (o prazo de bloquear e os avisos contam com ele). */
    suspend fun contarAoNucleo() {
        runCatching { App.aplicar(Api.objeto("calculadora.espelho", JSONObject().put("icone", escolhido != null))) }
    }

    // MARK: O icone do lancador

    private fun componente(contexto: Context, alias: String) = ComponentName(contexto.packageName, "app.escalibur.wallet.$alias")

    /** O alias ligado agora: o que o sistema guarda, ou o do manifesto (so o da Escalibur nasce ligado). */
    private fun ativo(contexto: Context, alias: String): Boolean = runCatching {
        when (contexto.packageManager.getComponentEnabledSetting(componente(contexto, alias))) {
            PackageManager.COMPONENT_ENABLED_STATE_ENABLED -> true
            PackageManager.COMPONENT_ENABLED_STATE_DEFAULT -> alias == ESCALIBUR
            else -> false
        }
    }.getOrDefault(alias == ESCALIBUR)

    private fun ligar(contexto: Context, alias: String, ligado: Boolean): Boolean = runCatching {
        val estado = if (ligado) PackageManager.COMPONENT_ENABLED_STATE_ENABLED else PackageManager.COMPONENT_ENABLED_STATE_DISABLED
        contexto.packageManager.setComponentEnabledSetting(componente(contexto, alias), estado, PackageManager.DONT_KILL_APP)
        ativo(contexto, alias) == ligado
    }.getOrDefault(false)

    /**
     * Depois de ligar o modo no cofre: a escolha gravada e o icone novo ligado ja (o antigo sai ao deixar o app). Falso se o
     * sistema nao ligou o icone: quem chama desfaz a marca pelo recibo, e nada fica meio ligado.
     */
    fun usarIcone(novo: Icone): Boolean {
        val anterior = escolhido
        val gravou = runCatching { arquivo(aplicativo).writeText(novo.alias) }.isSuccess
        if (!gravou || !ligar(aplicativo, novo.alias, true)) {
            // A escolha de antes volta: no ligar, nenhuma; na troca, a que ja valia.
            runCatching { if (anterior == null) arquivo(aplicativo).delete() else arquivo(aplicativo).writeText(anterior.alias) }
            return false
        }
        escolhido = novo
        atividade?.get()?.let { descreverTarefa(it) }
        return true
    }

    /** Depois de desligar no cofre: a escolha sai e o icone da Escalibur volta ja (as calculadoras saem ao deixar o app). */
    fun voltarAoNormal() {
        runCatching { arquivo(aplicativo).delete() }
        escolhido = null
        ligar(aplicativo, ESCALIBUR, true)
        atividade?.get()?.let { descreverTarefa(it) }
    }

    /** Apagar tudo: o modo sai com o cofre. */
    fun esquecer() {
        if (!::aplicativo.isInitialized) return
        if (escolhido != null || arquivo(aplicativo).exists()) voltarAoNormal()
    }

    /**
     * A escolha sem a marca no cofre (o desligar que parou no meio, a marca apagada com o cofre): com o cofre dizendo "nao
     * ligado" de verdade, a escolha sai. So com a carteira aberta ou na criacao do PIN; nunca travada, onde a calculadora vale.
     */
    fun conciliar() {
        if (!::aplicativo.isInitialized) return
        if (App.estado.fase != "locked" && App.estado.calculadora == "desligado" && escolhido != null) voltarAoNormal()
    }

    /**
     * O dono deixou o app (o `onStop`, fora da ida ao seletor de arquivos): o icone que deve ficar no lancador fica, e os outros
     * saem. Com a marca que o cofre nao sabe dizer, nada muda.
     */
    fun aplicarAoSair() {
        if (!::aplicativo.isInitialized) return
        val desejado = when {
            escolhido != null -> escolhido!!.alias
            App.estado.calculadora == "ligado" -> Icone.laranja.alias
            App.estado.calculadora == "desligado" -> ESCALIBUR
            else -> return
        }
        val outros = aliases - desejado
        if (ativo(aplicativo, desejado) && outros.none { ativo(aplicativo, it) }) return
        // Primeiro o que fica, depois o que sai: se o sistema recusar o que fica, nada sai.
        if (!ligar(aplicativo, desejado, true)) return
        outros.forEach { ligar(aplicativo, it, false) }
    }

    /** A Activity na frente: o cartao dos apps recentes leva o nome e o icone da calculadora com o modo ligado. */
    fun naFrente(activity: Activity) {
        atividade = WeakReference(activity)
        descreverTarefa(activity)
    }

    /**
     * O rotulo e o icone da tarefa nos apps recentes. A miniatura fica em branco de qualquer jeito: o FLAG_SECURE nao deixa o
     * sistema tirar a foto da tela (nem a da calculadora, que mostraria os digitos).
     */
    private fun descreverTarefa(activity: Activity) {
        val calculadora = if (ligado) icone else null
        runCatching {
            val descricao = if (Build.VERSION.SDK_INT >= 33) {
                ActivityManager.TaskDescription.Builder().apply {
                    if (calculadora != null) {
                        setLabel(activity.getString(R.string.calculadora))
                        setIcon(calculadora.mipmap)
                        setPrimaryColor(FUNDO)
                        setBackgroundColor(FUNDO)
                    }
                }.build()
            } else {
                antiga(activity, calculadora)
            }
            activity.setTaskDescription(descricao)
        }
    }

    /** Do Android 11 ao 12L, o construtor de antes do Builder. */
    @Suppress("DEPRECATION")
    private fun antiga(activity: Activity, calculadora: Icone?): ActivityManager.TaskDescription =
        if (calculadora != null) ActivityManager.TaskDescription(activity.getString(R.string.calculadora), calculadora.mipmap, FUNDO)
        else ActivityManager.TaskDescription()

    private const val FUNDO = 0xFF0D0D0F.toInt()
}

/** As cores da calculadora (ESPECIFICACAO.md §1, "Cores"). Sempre escura. Nada de lima, de espada nem do nome. */
object CoresDaCalculadora {
    val fundo = Color(0xFF0D0D0F)
    val digito = Color(0xFF1E1E22)
    val glifoDoDigito = Color(0xFFF2F2F2)
    val funcao = Color(0xFF2C2C31)
    val glifoDaFuncao = Color(0xFFC8C8CE)
    val operador = Color(0xFF3A3A41)
    val glifoDoOperador = Color.White
    val conta = Color(0xFF8A8A92)
    val numero = Color(0xFFF2F2F2)

    /** O "=" acompanha o icone: Laranja, Azul, Grafite (tecla clara, simbolo escuro) e Claro (azul). */
    fun igual(icone: ModoCalculadora.Icone): Pair<Color, Color> = when (icone) {
        ModoCalculadora.Icone.laranja -> Color(0xFFFF7A00) to Color.White
        ModoCalculadora.Icone.azul, ModoCalculadora.Icone.claro -> Color(0xFF2F7BFF) to Color.White
        ModoCalculadora.Icone.grafite -> Color(0xFFF2F2F2) to Color(0xFF111113)
    }

    /** O operador escolhido, aceso. Com o "=" claro (Grafite), o cinza medio, para so o "=" ter cor. */
    fun aceso(icone: ModoCalculadora.Icone): Pair<Color, Color> =
        if (icone == ModoCalculadora.Icone.grafite) Color(0xFF6E6E76) to Color.White else Color(0xFFF2F2F2) to Color(0xFF0D0D0F)
}

/** O visor que o nucleo devolve (`Calculadora.Visor`): nunca os digitos crus. */
data class Visor(val numero: String?, val conta: String, val operador: String?, val limpar: String, val virgula: String) {
    companion object {
        val zero = Visor("0", "", null, "AC", ",")
        fun de(json: JSONObject) = Visor(
            numero = if (json.isNull("numero")) null else json.optString("numero", "0"),
            conta = json.optString("conta"),
            operador = json.optString("operador").takeIf { it.isNotEmpty() && !json.isNull("operador") },
            limpar = json.optString("limpar", "AC"),
            virgula = json.optString("virgula", ","),
        )
    }
}

/** As teclas, na ordem da grade (4 colunas por 5 linhas), com o nome que o nucleo entende. */
private val linhas = listOf(
    listOf("limpar", "sinal", "porcento", "dividir"),
    listOf("7", "8", "9", "vezes"),
    listOf("4", "5", "6", "menos"),
    listOf("1", "2", "3", "mais"),
    listOf("apagar", "0", "virgula", "igual"),
)

/**
 * A calculadora: visor e teclado, 4 colunas por 5 linhas (ESPECIFICACAO.md §1). So desenha o visor que recebe e devolve as
 * teclas; quem decide o que o "=" faz e o nucleo. `aoTocar` nulo: so o desenho (a miniatura das telas de explicacao).
 */
@Composable
fun CaraDaCalculadora(
    visor: Visor, icone: ModoCalculadora.Icone, modifier: Modifier = Modifier, miniatura: Boolean = false, aoTocar: ((String) -> Unit)? = null,
) {
    // Na miniatura, a tela de um celular sem barra de navegacao: so os 44 de baixo.
    val baixoDoSistema = if (miniatura) 0.dp else WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()
    BoxWithConstraints(modifier.fillMaxSize().background(CoresDaCalculadora.fundo)) {
        val largura = maxWidth
        val lado = ((largura - 40.dp - 36.dp) / 4).coerceAtLeast(0.dp)
        Column(Modifier.fillMaxSize(), verticalArrangement = Arrangement.Bottom) {
            VisorDaCalculadora(visor, Modifier.padding(horizontal = 24.dp).padding(bottom = 18.dp), aoApagar = aoTocar?.let { tocar -> { tocar("apagar") } })
            Column(
                Modifier.padding(horizontal = 20.dp)
                    // O fundo da grade fica 44 acima da borda de baixo da tela, ou acima da barra de navegacao de botoes.
                    .padding(bottom = maxOf(44.dp, baixoDoSistema + 12.dp)),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                for (linha in linhas) {
                    Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                        for (tecla in linha) Tecla(tecla, visor, icone, lado, aoTocar)
                    }
                }
            }
        }
    }
}

@Composable
private fun VisorDaCalculadora(visor: Visor, modifier: Modifier, aoApagar: (() -> Unit)?) {
    val densidade = LocalDensity.current
    // Tamanho fixo, como no iPhone: o visor nao cresce com a letra do sistema (encolhe para caber).
    fun pontos(valor: Float) = with(densidade) { valor.dp.toSp() }
    val texto = visor.numero ?: t("Erro")
    val medidor = rememberTextMeasurer()
    val arrasto = with(densidade) { 36.dp.toPx() }
    Column(
        modifier.fillMaxWidth()
            .then(if (aoApagar == null) Modifier else Modifier.pointerInput(aoApagar) {
                // Arrastar o dedo no visor, para um lado ou para o outro, apaga o ultimo digito.
                var total = 0f
                detectHorizontalDragGestures(onDragStart = { total = 0f }, onDragEnd = { if (abs(total) > arrasto) aoApagar() }) { _, delta -> total += delta }
            }),
        horizontalAlignment = Alignment.End,
    ) {
        Text(
            visor.conta, maxLines = 1, overflow = TextOverflow.StartEllipsis,
            style = TextStyle(fontSize = pontos(20f), fontFamily = Letra.familia(FontWeight.Normal, 20f), color = CoresDaCalculadora.conta, textAlign = TextAlign.End),
            modifier = Modifier.fillMaxWidth().height(26.dp).clearAndSetSemantics {},
        )
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            val cheio = TextStyle(
                fontSize = pontos(88f), fontFamily = Letra.familia(FontWeight.Light, 88f), fontWeight = FontWeight.Light,
                letterSpacing = (-1.76f / 88f).em, fontFeatureSettings = "tnum", color = CoresDaCalculadora.numero, textAlign = TextAlign.End,
            )
            // Encolhe na proporcao da largura que falta; so o extremo (16 digitos com separadores) desce ate 26.
            val medida = medidor.measure(texto, cheio, maxLines = 1).size.width.toFloat()
            val cabe = with(densidade) { maxWidth.toPx() }
            val escala = if (medida > cabe && medida > 0f) (cabe / medida).coerceAtLeast(26f / 88f) else 1f
            Text(
                texto, maxLines = 1, softWrap = false,
                style = cheio.copy(fontSize = pontos(88f * escala)),
                modifier = Modifier.fillMaxWidth().semantics { contentDescription = texto },
            )
        }
    }
}

/**
 * Uma tecla. O toque: a tecla clareia 8% por 80 ms, igual em todas, inclusive no "=" de uma tentativa de PIN. Sem vibracao,
 * sem som, sem animacao diferente.
 */
@Composable
private fun Tecla(nome: String, visor: Visor, icone: ModoCalculadora.Icone, lado: Dp, aoTocar: ((String) -> Unit)?) {
    val densidade = LocalDensity.current
    fun pontos(valor: Float) = with(densidade) { valor.dp.toSp() }
    val (fundo, glifo) = when {
        nome.length == 1 || nome == "virgula" -> CoresDaCalculadora.digito to CoresDaCalculadora.glifoDoDigito
        nome in setOf("apagar", "limpar", "sinal", "porcento") -> CoresDaCalculadora.funcao to CoresDaCalculadora.glifoDaFuncao
        nome == "igual" -> CoresDaCalculadora.igual(icone)
        else -> if (visor.operador == nome) CoresDaCalculadora.aceso(icone) else CoresDaCalculadora.operador to CoresDaCalculadora.glifoDoOperador
    }
    val interacao = remember { MutableInteractionSource() }
    var aceso by remember { mutableStateOf(false) }
    LaunchedEffect(interacao) {
        interacao.interactions.collect { evento ->
            if (evento is PressInteraction.Press) {
                aceso = true
                launch { delay(80); aceso = false }
            }
        }
    }
    val forma = RoundedCornerShape(lado * 0.28f)
    Box(
        Modifier.size(lado).clip(forma).background(fundo)
            .drawWithContent { drawContent(); if (aceso) drawRect(Color.White.copy(alpha = 0.08f)) }
            .then(if (aoTocar == null) Modifier else Modifier.clickable(interacao, indication = null, role = Role.Button) { aoTocar(nome) })
            .semantics { contentDescription = descricaoDaTecla(nome, visor) },
        contentAlignment = Alignment.Center,
    ) {
        fun estiloDe(tamanho: Float, peso: FontWeight) = TextStyle(fontSize = pontos(tamanho), fontFamily = Letra.familia(peso, tamanho), fontWeight = peso, color = glifo)
        when (nome) {
            "apagar" -> Icone(Icones.apagarLetra, glifo, tamanho = 24.dp)
            "limpar" -> Text(visor.limpar, style = estiloDe(26f, FontWeight.Medium))
            "sinal" -> Text("±", style = estiloDe(26f, FontWeight.Medium))
            "porcento" -> Text("%", style = estiloDe(26f, FontWeight.Medium))
            "virgula" -> Text(visor.virgula, style = estiloDe(32f, FontWeight.Normal))
            "igual" -> Text("=", style = estiloDe(36f, FontWeight.Normal))
            "mais" -> Text("+", style = estiloDe(36f, FontWeight.Normal))
            "menos" -> Text("−", style = estiloDe(36f, FontWeight.Normal))
            "vezes" -> Text("×", style = estiloDe(36f, FontWeight.Normal))
            "dividir" -> Text("÷", style = estiloDe(36f, FontWeight.Normal))
            else -> Text(nome, style = estiloDe(32f, FontWeight.Normal))
        }
    }
}

private fun descricaoDaTecla(nome: String, visor: Visor): String = when (nome) {
    "virgula" -> t("Vírgula")
    "apagar" -> t("Apagar o último dígito")
    "limpar" -> if (visor.limpar == "C") t("Apagar entrada") else t("Apagar tudo")
    "sinal" -> t("Trocar sinal")
    "porcento" -> t("Por cento")
    "mais" -> t("Mais")
    "menos" -> t("Menos")
    "vezes" -> t("Multiplicar")
    "dividir" -> t("Dividir")
    "igual" -> t("Igual")
    else -> nome
}

/** O que a calculadora mostra depois do PIN certo, quando a carteira nao abre agora. So quem acertou o PIN chega aqui. */
sealed class AvisoDaCalculadora {
    /** A biometria mudou ou foi apagada: a espera de 24 horas, ate `prazo` (relogio monotono, em milissegundos). */
    class BiometriaMudou(val prazo: Long) : AvisoDaCalculadora()
    /** O texto de uma recusa que ja existe no app (biometria bloqueada pelo sistema, indisponivel). */
    class Mensagem(val texto: String) : AvisoDaCalculadora()
    /** A biometria desligada sem queda (estado de defeito, revisao final P2): o dono confirma, e o proximo PIN certo abre. */
    data object BiometriaDesligada : AvisoDaCalculadora()
}

/**
 * O app travado com o modo calculadora: a calculadora, sem biometria automatica, sem "Esqueci o PIN" e sem nada por cima
 * (projeto, parte B). As teclas vao ao nucleo uma de cada vez, na ordem do toque.
 */
@Composable
fun TelaDaCalculadora(vinda: Int) {
    val escopo = rememberCoroutineScope()
    var visor by remember { mutableStateOf(Visor.zero) }
    var aviso by remember { mutableStateOf<AvisoDaCalculadora?>(null) }
    val teclas = remember { Channel<String>(Channel.UNLIMITED) }

    suspend fun conferir() {
        val resposta = runCatching { Api.objeto("calculadora.conferir") }.getOrNull() ?: return
        if (resposta.has("fase") && resposta.has("biometria")) {
            // PIN certo e biometria: a carteira completa, como o destravar normal.
            App.aplicar(resposta)
            return
        }
        // PIN errado, espera, biometria cancelada, cofre mudo: nada muda na tela. So com o PIN conferido e certo, a explicacao.
        aviso = when (resposta.optString("aviso")) {
            "biometriaMudou" -> AvisoDaCalculadora.BiometriaMudou(SystemClock.elapsedRealtime() + (resposta.optDouble("segundos", 0.0) * 1000).toLong())
            "biometriaDesligada" -> AvisoDaCalculadora.BiometriaDesligada
            "recusa" -> Autorizacao.mensagemDeRecusa(FalhaDoNucleo(resposta.optString("codigo"), resposta))?.let { AvisoDaCalculadora.Mensagem(it) }
            else -> null
        }
    }

    LaunchedEffect(Unit) {
        for (tecla in teclas) {
            val resposta = runCatching { Api.objeto("calculadora.tecla", JSONObject().put("tecla", tecla)) }.getOrNull() ?: continue
            visor = Visor.de(resposta)
            if (resposta.optBoolean("conferir")) escopo.launch { conferir() }
        }
    }
    // A cada vinda (e ao travar, que monta esta tela de novo): a calculadora zerada. O nucleo ja zerou ao ir para o fundo.
    // Zerar tambem arma a unica chance do PIN desta abertura (CalculatorPINGate, 10/12/2026); nenhuma tecla arma.
    LaunchedEffect(vinda) {
        aviso = null
        runCatching { visor = Visor.de(Api.objeto("calculadora.zerar")) }
    }

    val atual = aviso
    if (atual != null) {
        TelaDoAvisoDaCalculadora(atual) {
            escopo.launch {
                // O dono viu e confirmou: o proximo "=" com o PIN certo abre, uma vez.
                if (atual is AvisoDaCalculadora.BiometriaDesligada) runCatching { Api.objeto("calculadora.avisoVisto") }
                aviso = null
                runCatching { visor = Visor.de(Api.objeto("calculadora.zerar")) }
            }
        }
    } else {
        CaraDaCalculadora(visor, ModoCalculadora.icone) { tecla -> teclas.trySend(tecla) }
    }
}

/** A explicacao depois do PIN certo, no visual da Escalibur: so quem acertou o PIN ve. */
@Composable
private fun TelaDoAvisoDaCalculadora(aviso: AvisoDaCalculadora, aoVoltar: () -> Unit) {
    androidx.activity.compose.BackHandler { aoVoltar() }
    Column(Modifier.fillMaxSize().background(Paleta.vazio).statusBarsPadding().navigationBarsPadding()) {
        Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(top = 54.dp)) {
            Box(Modifier.fillMaxWidth().heightIn(min = 150.dp), contentAlignment = Alignment.Center) { Icone(Icones.digital, Paleta.tinta, tamanho = 56.dp) }
            when (aviso) {
                is AvisoDaCalculadora.BiometriaMudou -> {
                    Text(t("A biometria mudou"), style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(horizontal = Espaco.margem))
                    Text(t("A biometria deste celular mudou ou foi apagada depois que o modo foi ligado. Por segurança, a carteira só abre pela calculadora 24 horas depois, com o PIN."),
                         style = estilo(Tipo.corpo), color = Paleta.tintaSuave, modifier = Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.xs))
                    var agora by remember { mutableLongStateOf(SystemClock.elapsedRealtime()) }
                    LaunchedEffect(Unit) { while (true) { delay(30_000); agora = SystemClock.elapsedRealtime() } }
                    Column(
                        Modifier.padding(horizontal = Espaco.margem).padding(top = 18.dp).fillMaxWidth()
                            .clip(RoundedCornerShape(Raio.cartao)).background(Paleta.corpo).border(1.dp, Paleta.borda, RoundedCornerShape(Raio.cartao))
                            .padding(vertical = 18.dp, horizontal = Espaco.md),
                        verticalArrangement = Arrangement.spacedBy(Espaco.xs),
                    ) {
                        Text(t("Abre com o PIN em"), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                        Text(restante((aviso.prazo - agora) / 1000.0), style = estilo(Tipo.numero), color = Paleta.tinta)
                    }
                    Text(t("O celular precisa ficar ligado. Lá dentro, dá para ligar a biometria de novo."),
                         style = estilo(Tipo.nota), color = Paleta.tintaApagada, modifier = Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.sm))
                }
                AvisoDaCalculadora.BiometriaDesligada -> {
                    Text(t("A biometria está desligada"), style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(horizontal = Espaco.margem))
                    Text(t("A calculadora pede o PIN e a biometria, e a biometria está desligada nesta carteira. Ligue a biometria de novo em Ajustes, Segurança. Para entrar agora, toque em Continuar e digite o PIN de novo."),
                         style = estilo(Tipo.corpo), color = Paleta.tintaSuave, modifier = Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.xs))
                }
                is AvisoDaCalculadora.Mensagem -> {
                    Text(aviso.texto, style = estilo(Tipo.corpo), color = Paleta.tintaSuave, modifier = Modifier.padding(horizontal = Espaco.margem))
                }
            }
        }
        BotaoSecundario(if (aviso is AvisoDaCalculadora.BiometriaDesligada) t("Continuar") else t("Voltar para a calculadora"),
                        Modifier.padding(horizontal = Espaco.margem).padding(bottom = Espaco.xs), acao = aoVoltar)
    }
}

/** "23 h 52 min", "45 min". */
private fun restante(segundos: Double): String {
    val minutos = kotlin.math.ceil(segundos / 60).toInt().coerceAtLeast(0)
    val horas = minutos / 60
    val resto = minutos % 60
    return if (horas == 0) t("%lld min", resto) else t("%lld h %lld min", horas, resto)
}

/**
 * O icone de calculadora desenhado em vetor, para as telas da carteira (a escolha e a linha "Icone"): a mesma composicao dos
 * PNGs do iOS (tools/icones-calculadora/gerar.swift), num quadro de 1024.
 */
@Composable
fun IconeDaCalculadora(icone: ModoCalculadora.Icone, tamanho: Dp = 60.dp, modifier: Modifier = Modifier) {
    Canvas(modifier.size(tamanho).clip(RoundedCornerShape(tamanho * 0.2237f)).clearAndSetSemantics {}) {
        val s = size.width / 1024f
        drawRect(icone.fundo)
        drawRoundRect(icone.borda, Offset(6 * s, 6 * s), Size(1012 * s, 1012 * s),
                      androidx.compose.ui.geometry.CornerRadius(223 * s), style = Stroke(12 * s))
        val p0 = 60f
        val p1 = 60f + 430f + 44f
        val k = 430f
        for ((x, y, acento) in listOf(Triple(p0, p0, false), Triple(p1, p0, false), Triple(p0, p1, false), Triple(p1, p1, true))) {
            drawPath(superelipse(x * s, y * s, k * s), if (acento) icone.acento else icone.tecla)
        }
        fun barra(cx: Float, cy: Float, w: Float, h: Float, cor: Color) =
            drawRect(cor, Offset((cx - w / 2) * s, (cy - h / 2) * s), Size(w * s, h * s))
        val a = p0 + k / 2
        val b = p1 + k / 2
        barra(a, a, 190f, 36f, icone.glifo)
        barra(a, a, 36f, 190f, icone.glifo)
        barra(b, a, 190f, 36f, icone.glifo)
        val xl = 160f * sqrt(2f) - 36f
        translate(a * s, b * s) {
            rotate(45f, pivot = Offset.Zero) {
                drawRect(icone.glifo, Offset(-xl / 2 * s, -18 * s), Size(xl * s, 36 * s))
                drawRect(icone.glifo, Offset(-18 * s, -xl / 2 * s), Size(36 * s, xl * s))
            }
        }
        barra(b, b - 39f, 190f, 32f, icone.sobreAcento)
        barra(b, b + 39f, 190f, 32f, icone.sobreAcento)
    }
}

/** Superelipse com expoente 3,8, como a tecla do icone. */
private fun superelipse(x: Float, y: Float, lado: Float): Path {
    val caminho = Path()
    val n = 3.8
    val cx = x + lado / 2
    val cy = y + lado / 2
    val r = lado / 2
    for (i in 0 until 128) {
        val t = i / 128.0 * Math.PI * 2
        val c = cos(t)
        val sn = sin(t)
        val px = cx + r * (if (c < 0) -1 else 1) * abs(c).pow(2 / n).toFloat()
        val py = cy + r * (if (sn < 0) -1 else 1) * abs(sn).pow(2 / n).toFloat()
        if (i == 0) caminho.moveTo(px, py) else caminho.lineTo(px, py)
    }
    caminho.close()
    return caminho
}
