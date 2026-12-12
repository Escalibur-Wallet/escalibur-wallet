package app.escalibur.wallet.ui.comp

import android.os.Build
import android.view.View
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.window.DialogWindowProvider

/**
 * A protecao da janela principal (`MainActivity`) numa janela propria, de dialogo ou popup do Compose.
 * Cada uma e outra janela, e a raiz dela nao herda nada da Activity (auditoria de 03/11/2026): sem
 * isto, no Android 14 em diante, um servico de acessibilidade que nao se diz ferramenta lia o "Minhas
 * carteiras" do envio, com o endereco da carteira com passphrase. Todo dialogo e popup chama esta
 * funcao no comeco do conteudo; o `verificar.sh` confere.
 */
@Composable
fun ProtegerJanela() {
    val vista = LocalView.current
    // A janela entra na lista das proprias (`JanelasProprias`): some na hora ao sair do app e ao travar.
    DisposableEffect(vista) {
        val janela = (vista.parent as? DialogWindowProvider)?.window
        val raiz = janela?.decorView ?: vista.rootView
        val registro = JanelasProprias.abrir(raiz, janela, daCarteira = app.escalibur.wallet.ui.App.estado.fase == "unlocked")
        onDispose { JanelasProprias.fechar(registro) }
    }
    SideEffect {
        val janela = (vista.parent as? DialogWindowProvider)?.window
        // No popup nao ha `Window`: a raiz e a propria vista que o Compose pos no WindowManager.
        val raiz = janela?.decorView ?: vista.rootView
        raiz.filterTouchesWhenObscured = true
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            raiz.setAccessibilityDataSensitive(View.ACCESSIBILITY_DATA_SENSITIVE_YES)
        }
        if (janela != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) janela.setHideOverlayWindows(true)
        // No Android 11, o toque com janela de outro app por cima tambem nao vale no dialogo (como na MainActivity).
        val original: android.view.Window.Callback? = janela?.callback
        if (janela != null && Build.VERSION.SDK_INT < Build.VERSION_CODES.S && original != null && original !is ToqueCoberto.Filtro) {
            janela.callback = ToqueCoberto.Filtro(original)
        }
    }
}

/**
 * As janelas proprias do app abertas agora: cada dialogo e popup do Compose (todos comecam com `ProtegerJanela`). Elas ficam
 * acima da janela da Activity, e a capa da volta ao app (a caixa vazia da `Raiz` enquanto o nucleo decide se trava) e a
 * calculadora ficam embaixo delas. Com um dialogo aberto ao sair do app, ele aparecia por cima da capa na volta e, ao
 * travar, por cima da tela do PIN durante o esmaecer (relato do dono, 10/12/2026, no iPhone; aqui, o mesmo desenho).
 *
 * Agora: ao sair do app (`Ciclo.foiParaSegundoPlano`, na hora, sem esperar quadro) todas somem; na volta, so voltam se a
 * carteira continuar aberta (dentro do prazo). Ao travar (`App.aplicar`), as da carteira somem na hora e nao voltam: saem da
 * arvore com a carteira. As abertas com o app ja travado (as da tela do PIN) voltam na volta ao app.
 */
object JanelasProprias {
    class Registro internal constructor(
        val raiz: java.lang.ref.WeakReference<View>, val janela: java.lang.ref.WeakReference<android.view.Window>?, val daCarteira: Boolean,
    ) {
        /** O escurecimento do fundo que o dialogo tinha antes de sumir, para voltar igual. */
        internal var escuro: Float? = null
    }

    private val abertas = mutableListOf<Registro>()
    /** Fora do app agora: a janela aberta neste meio tempo ja nasce escondida. */
    private var foraDoApp = false
    /** Travou: a da carteira que ainda abrir (a arvore saindo) ja nasce escondida. */
    private var travado = false

    fun abrir(raiz: View, janela: android.view.Window?, daCarteira: Boolean): Registro {
        abertas.removeAll { it.raiz.get() == null }
        val registro = Registro(java.lang.ref.WeakReference(raiz), janela?.let { java.lang.ref.WeakReference(it) }, daCarteira)
        abertas.add(registro)
        if (RegraDasJanelas.escondida(daCarteira, foraDoApp, travado)) mostrar(registro, raiz, escondida = true)
        return registro
    }

    /**
     * Some ou volta. O dialogo escondido tambem deixa de escurecer o fundo: sem isto, a capa da volta e a calculadora ficavam
     * escurecidas pela janela invisivel ate ela sair da arvore, e isso entregava que havia algo aberto (revisao de 11/12/2026).
     */
    private fun mostrar(registro: Registro, raiz: View, escondida: Boolean) {
        raiz.visibility = if (escondida) View.INVISIBLE else View.VISIBLE
        val janela = registro.janela?.get() ?: return
        if (escondida) {
            if (registro.escuro == null) registro.escuro = janela.attributes.dimAmount
            janela.setDimAmount(0f)
        } else {
            registro.escuro?.let { janela.setDimAmount(it) }
            registro.escuro = null
        }
    }

    fun fechar(registro: Registro) {
        abertas.remove(registro)
    }

    /** O app saiu da frente: tudo some, antes da miniatura dos recentes e da volta. */
    fun saiuDoApp() {
        foraDoApp = true
        aplicar()
    }

    /** O nucleo respondeu na volta: `aberta`, a carteira continua aberta (dentro do prazo). */
    fun voltou(aberta: Boolean) {
        foraDoApp = false
        travado = !aberta
        aplicar()
    }

    /** A carteira travou (ou foi apagada): as janelas dela somem na hora, e saem da arvore logo depois. */
    fun travou() {
        travado = true
        aplicar()
    }

    /** A carteira abriu: as janelas novas dela aparecem. */
    fun destravou() {
        travado = false
        aplicar()
    }

    private fun aplicar() {
        abertas.removeAll { it.raiz.get() == null }
        for (registro in abertas) {
            val raiz = registro.raiz.get() ?: continue
            mostrar(registro, raiz, RegraDasJanelas.escondida(registro.daCarteira, foraDoApp, travado))
        }
    }
}

/** A regra, sem Android, para conferir: fora do app, nenhuma; travado, nenhuma da carteira. */
object RegraDasJanelas {
    fun escondida(daCarteira: Boolean, foraDoApp: Boolean, travado: Boolean): Boolean = foraDoApp || (travado && daCarteira)
}

/**
 * O toque que chega com uma janela de outro app cobrindo parte da tela, no Android 11 (do 12 em diante a janela de cima
 * some, `setHideOverlayWindows`). Recusado, com o aviso no maximo a cada 4 segundos (auditoria 8, 14/11/2026).
 */
object ToqueCoberto {
    private var ultimoAviso = 0L

    fun recusa(evento: android.view.MotionEvent): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) return false
        val coberto = android.view.MotionEvent.FLAG_WINDOW_IS_PARTIALLY_OBSCURED or android.view.MotionEvent.FLAG_WINDOW_IS_OBSCURED
        if (evento.flags and coberto == 0) return false
        val agora = android.os.SystemClock.elapsedRealtime()
        if (evento.actionMasked == android.view.MotionEvent.ACTION_DOWN && agora - ultimoAviso > 4_000) {
            ultimoAviso = agora
            Avisos.mostrar(app.escalibur.wallet.ui.t("Outro app está desenhando por cima da Escalibur. Feche a janela dele (bolha de conversa, filtro de tela, gravador) para tocar na carteira."))
        }
        return true
    }

    /** O `Window.Callback` do dialogo, com a mesma recusa antes de tudo. */
    class Filtro(private val original: android.view.Window.Callback) : android.view.Window.Callback by original {
        override fun dispatchTouchEvent(evento: android.view.MotionEvent): Boolean {
            if (!recusa(evento)) return original.dispatchTouchEvent(evento)
            cancelar(evento) { original.dispatchTouchEvent(it) }
            return true
        }
    }

    /** O gesto que comecou sem janela por cima e e recusado no meio: um ACTION_CANCEL para nada ficar apertado (rodada 1). */
    fun cancelar(evento: android.view.MotionEvent, entregar: (android.view.MotionEvent) -> Unit) {
        if (evento.actionMasked == android.view.MotionEvent.ACTION_DOWN) return
        val cancelado = android.view.MotionEvent.obtain(evento).apply { action = android.view.MotionEvent.ACTION_CANCEL }
        entregar(cancelado)
        cancelado.recycle()
    }
}

/**
 * O popup do Compose nao tem `Window`, e o `ProtegerJanela` nao pega o toque dele: no Android 11, o toque com janela de outro
 * app por cima e consumido aqui, antes do conteudo (rodada 1 da auditoria 8).
 */
fun androidx.compose.ui.Modifier.recusaToqueCoberto(): androidx.compose.ui.Modifier =
    this.then(androidx.compose.ui.Modifier.pointerInput(Unit) {
        awaitPointerEventScope {
            while (true) {
                val evento = awaitPointerEvent(androidx.compose.ui.input.pointer.PointerEventPass.Initial)
                val nativo = evento.motionEvent ?: continue
                if (ToqueCoberto.recusa(nativo)) evento.changes.forEach { it.consume() }
            }
        }
    })
