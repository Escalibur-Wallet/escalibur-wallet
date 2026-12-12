package app.escalibur.wallet.ui.pin

import app.escalibur.wallet.ui.comp.Girando
import app.escalibur.wallet.ui.comp.seguraToques
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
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
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.scale
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.ui.focus.FocusRequester
import app.escalibur.wallet.ui.comp.BotaoPrimario
import app.escalibur.wallet.ui.comp.BotaoTerciario
import app.escalibur.wallet.ui.comp.EntradaDeSegredo
import app.escalibur.wallet.ui.comp.Icone
import app.escalibur.wallet.ui.comp.Icones
import app.escalibur.wallet.ui.comp.Segredo
import app.escalibur.wallet.ui.comp.acimaDoTeclado
import app.escalibur.wallet.ui.tema.Raio
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Altura
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import kotlin.math.sin

/**
 * O PIN em digitacao. Os digitos vao direto para um byte[] de tamanho fixo: o PIN nunca vira
 * String, nem estado de texto, nem passa por teclado do sistema (que aprende o que se digita).
 * `tamanhos`: os que fecham o PIN (os do cofre, ao conferir; o escolhido, ao criar). Com dois, o
 * PIN fecha sozinho no maior e o menor vai pela tecla OK.
 */
@Stable
class EntradaDoPin(tamanhos: Set<Int>, codigo: Boolean = false) {
    var tamanhos by mutableStateOf(tamanhos)
        private set

    /**
     * O codigo com letras e numeros no lugar do PIN (pedido do dono, 07/12/2026): a tela mostra o campo de senha, sempre no
     * Safe Keyboard, e o envio e pelo botao (o tamanho e livre). Conferindo, vem do cofre; escolhendo, do dono.
     */
    var codigo by mutableStateOf(codigo)
        private set

    /** O que se digita no codigo: bytes que o app zera, nunca String. Para de crescer nos 64 bytes do cofre. */
    val texto = Segredo(limiteDeBytes = 64)

    init { synchronized(vivas) { vivas.add(this) } }

    companion object {
        /** Toda entrada de PIN viva, sem segura-la: sair do app ou travar zera os digitos ja digitados (05/11/2026). O
         * `onDispose` da tela nao roda com a composicao parada no fundo. */
        private val vivas: MutableSet<EntradaDoPin> = java.util.Collections.newSetFromMap(java.util.WeakHashMap())

        fun limparTodas() {
            val todas = synchronized(vivas) { app.escalibur.wallet.ui.comp.copiaFraca(vivas) }
            todas.forEach { it.limpar() }
        }
    }
    var quantos by mutableIntStateOf(0)
        private set
    var erro by mutableStateOf<String?>(null)
    var tremida by mutableIntStateOf(0)
        private set
    private var digitos = ByteArray(6)

    val tamanho: Int get() = tamanhos.maxOrNull() ?: 6
    /** O codigo pode ir: de 4 a 64 bytes (nunca barra o fraco; o cofre confere a forma). */
    val podeEnviar: Boolean get() = codigo && texto.tamanho > 0 && texto.quantosBytes in 4..64
    val aceitaMenor: Boolean get() = tamanhos.size > 1 && quantos in tamanhos && quantos < tamanho
    val completo: Boolean get() = quantos == tamanho

    fun escolher(novo: Int) {
        if (novo != 4 && novo != 6) return
        limpar()
        tamanhos = setOf(novo)
        codigo = false
    }

    /** Passa a escolher um codigo com letras e numeros. Apaga o que foi digitado. */
    fun escolherCodigo() {
        limpar()
        tamanhos = setOf(6)
        codigo = true
    }

    /** Os tamanhos e o tipo do PIN do cofre, com nada digitado (o app voltou, ou o cofre mudou). */
    fun usarTamanhos(novos: Set<Int>, codigoDoCofre: Boolean) {
        if (quantos == 0 && texto.tamanho == 0) {
            tamanhos = novos
            codigo = codigoDoCofre
        }
    }

    fun digitar(digito: Int) {
        if (codigo || quantos >= tamanho) return
        digitos[quantos] = (0x30 + digito).toByte()
        quantos++
    }

    fun apagar() {
        if (quantos == 0) return
        quantos--
        digitos[quantos] = 0
    }

    /** Entrega o PIN digitado (quem recebe zera) e comeca do zero. */
    fun tirar(): ByteArray {
        val pin = if (codigo) texto.bytes() else digitos.copyOf(quantos)
        digitos.fill(0)
        quantos = 0
        texto.clearText()
        erro = null
        return pin
    }

    fun falhar(mensagem: String) {
        erro = mensagem
        tremida++
        digitos.fill(0)
        quantos = 0
        texto.clearText()
    }

    fun limpar() {
        digitos.fill(0)
        quantos = 0
        texto.clearText()
        erro = null
    }
}

/** Um ponto por digito. Erro: os pontos apagam, os aros ficam vermelhos e uma sacudida curta. */
@Composable
fun PontosDoPin(preenchidos: Int, tamanho: Int, falhou: Boolean, tremida: Int) {
    val deslocamento = remember { Animatable(0f) }
    LaunchedEffect(tremida) {
        if (tremida > 0) {
            deslocamento.snapTo(0f)
            deslocamento.animateTo(1f, tween(260))
        }
    }
    Row(
        Modifier
            .offset(x = (10 * sin(deslocamento.value * Math.PI * 6)).dp)
            .semantics { contentDescription = t("%lld de %lld dígitos", preenchidos, tamanho) },
        horizontalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        repeat(tamanho) { indice ->
            val cheio = indice < preenchidos
            val escala by animateFloatAsState(if (cheio) 1f else 0.6f, tween(120), label = "ponto")
            Box(Modifier.size(12.dp).border(1.5.dp, if (falhou) Paleta.baixa else Paleta.tintaApagada, CircleShape), contentAlignment = Alignment.Center) {
                if (cheio) Box(Modifier.size(12.dp).scale(escala).clip(CircleShape).background(Paleta.tinta))
            }
        }
    }
}

/** Os dez numeros em ordem sorteada (Fisher-Yates), pelo SecureRandom do sistema. */
private fun numerosSorteados(): List<Int?> {
    val aleatorio = java.security.SecureRandom()
    val numeros = MutableList<Int?>(10) { it }
    for (posicao in numeros.size - 1 downTo 1) {
        val outra = aleatorio.nextInt(posicao + 1)
        val guardado = numeros[posicao]
        numeros[posicao] = numeros[outra]
        numeros[outra] = guardado
    }
    return numeros
}

/** O teclado do PIN: plano, sem letras. */
@Composable
fun TecladoDoPin(entrada: EntradaDoPin, ligado: Boolean, iconeDeBiometria: ImageVector? = null, aoUsarBiometria: (() -> Unit)? = null, aoCompletar: () -> Unit) {
    val haptico = LocalHapticFeedback.current
    // A ordem dos numeros, sorteada toda vez que o teclado aparece e a cada PIN errado (pedido do dono,
    // 24/10/2026, como no iOS): quem olha por cima do ombro, ou a marca do dedo na tela, nao leva o PIN
    // pela posicao das teclas.
    var digitos by remember { mutableStateOf(numerosSorteados()) }
    LaunchedEffect(entrada.tremida) { if (entrada.tremida > 0) digitos = numerosSorteados() }
    val linhas = listOf(digitos.subList(0, 3), digitos.subList(3, 6), digitos.subList(6, 9), listOf(null, digitos[9], -1))
    Column(verticalArrangement = Arrangement.spacedBy(18.dp)) {
        for (linha in linhas) {
            Row(horizontalArrangement = Arrangement.spacedBy(26.dp)) {
                for (tecla in linha) {
                    when (tecla) {
                        -1 -> TeclaDeFuncao(Icones.apagarLetra, t("Apagar"), ligado) { entrada.apagar() }
                        null -> when {
                            entrada.aceitaMenor -> Tecla("OK", ligado) { aoCompletar() }
                            iconeDeBiometria != null && aoUsarBiometria != null -> TeclaDeFuncao(iconeDeBiometria, t("Usar a biometria"), ligado, aoUsarBiometria)
                            else -> Spacer(Modifier.size(Altura.teclaDoPin))
                        }
                        else -> Tecla("$tecla", ligado) {
                            haptico.performHapticFeedback(HapticFeedbackType.KeyboardTap)
                            entrada.digitar(tecla)
                            if (entrada.completo) aoCompletar()
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun Tecla(texto: String, ligado: Boolean, acao: () -> Unit) {
    val interacao = remember { MutableInteractionSource() }
    val apertado by interacao.collectIsPressedAsState()
    val escala by animateFloatAsState(if (apertado) 0.94f else 1f, tween(100), label = "tecla")
    Box(
        Modifier
            .size(Altura.teclaDoPin)
            .graphicsLayer { scaleX = escala; scaleY = escala }
            .clip(CircleShape)
            .background(if (apertado) Paleta.borda else Paleta.trilho)
            .clickable(interacao, indication = null, enabled = ligado, onClick = acao),
        contentAlignment = Alignment.Center,
    ) {
        Text(texto, style = estilo(Tipo.tecla), color = Paleta.tinta)
    }
}

@Composable
private fun TeclaDeFuncao(icone: ImageVector, descricao: String, ligado: Boolean, acao: () -> Unit) {
    Box(
        Modifier.size(Altura.teclaDoPin).clip(CircleShape).clickable(enabled = ligado, onClickLabel = descricao, onClick = acao),
        contentAlignment = Alignment.Center,
    ) {
        Icone(icone, Paleta.tintaSuave, tamanho = 26.dp, descricao = descricao)
    }
}

/**
 * Tela de PIN completa: titulo, texto, pontos, erro, teclado e rodape. `reservaDoSubtitulo`: o
 * texto mais longo que o subtitulo pode ter nesta sequencia, para o teclado nao mudar de lugar.
 */
@Composable
fun TelaDoPin(
    titulo: String,
    subtitulo: String?,
    entrada: EntradaDoPin,
    modifier: Modifier = Modifier,
    reservaDoSubtitulo: String? = null,
    trabalhando: Boolean = false,
    topo: (@Composable () -> Unit)? = null,
    iconeDeBiometria: ImageVector? = null,
    aoUsarBiometria: (() -> Unit)? = null,
    aoCompletar: () -> Unit,
    rodape: @Composable ColumnScope.() -> Unit = {},
) {
    val haptico = LocalHapticFeedback.current
    LaunchedEffect(entrada.tremida) { if (entrada.tremida > 0) haptico.performHapticFeedback(HapticFeedbackType.Reject) }
    Column(
        // O codigo com letras sobe o Safe Keyboard: a tela fica acima dele, com o campo e o Continuar a vista (07/12/2026).
        modifier.fillMaxSize().background(Paleta.vazio).seguraToques().statusBarsPadding().navigationBarsPadding().acimaDoTeclado(),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Spacer(Modifier.weight(1f).heightIn(min = Espaco.xs))
        topo?.invoke()
        Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
            Text(titulo, style = estilo(Tipo.titulo), color = Paleta.tinta, textAlign = TextAlign.Center, modifier = Modifier.padding(horizontal = Espaco.margem))
            if (subtitulo != null) {
                Box(Modifier.padding(horizontal = Espaco.xl), contentAlignment = Alignment.TopCenter) {
                    if (reservaDoSubtitulo != null) {
                        Text(reservaDoSubtitulo, style = estilo(Tipo.corpo), color = Paleta.vazio.copy(alpha = 0f), textAlign = TextAlign.Center)
                    }
                    Text(subtitulo, style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center)
                }
            }
        }
        Spacer(Modifier.weight(0.6f).heightIn(min = Espaco.sm))
        Box(Modifier.height(24.dp), contentAlignment = Alignment.Center) {
            if (trabalhando) {
                Girando(Paleta.tintaSuave, 20.dp)
            } else if (!entrada.codigo) {
                PontosDoPin(entrada.quantos, entrada.tamanho, entrada.erro != null && entrada.quantos == 0, entrada.tremida)
            }
        }
        Text(
            entrada.erro ?: " ", style = estilo(Tipo.nota), color = Paleta.baixa, textAlign = TextAlign.Center,
            modifier = Modifier.heightIn(min = 40.dp).padding(horizontal = Espaco.margem).padding(top = Espaco.sm),
        )
        Spacer(Modifier.weight(0.4f).heightIn(min = Espaco.md))
        if (entrada.codigo) {
            CampoDoCodigo(entrada, !trabalhando, aoUsarBiometria.takeIf { iconeDeBiometria != null }, aoCompletar)
        } else {
            TecladoDoPin(entrada, !trabalhando, iconeDeBiometria, aoUsarBiometria, aoCompletar)
        }
        Column(
            Modifier.fillMaxWidth().padding(top = Espaco.md, bottom = Espaco.xs),
            horizontalAlignment = Alignment.CenterHorizontally, content = rodape,
        )
        Spacer(Modifier.height(Espaco.lg))
    }
}

/**
 * O codigo com letras e numeros, no lugar dos pontos e do teclado de numeros (pedido do dono, 07/12/2026): o campo de senha
 * que escreve em bytes zeraveis, sempre no Safe Keyboard (sem o globo, com o ajuste ligado ou nao), e o botao de continuar.
 */
@Composable
private fun CampoDoCodigo(entrada: EntradaDoPin, ligado: Boolean, aoUsarBiometria: (() -> Unit)?, aoCompletar: () -> Unit) {
    val foco = remember { FocusRequester() }
    val deslocamento = remember { Animatable(0f) }
    LaunchedEffect(entrada.tremida) {
        if (entrada.tremida > 0) {
            deslocamento.snapTo(0f)
            deslocamento.animateTo(1f, tween(260))
        }
    }
    LaunchedEffect(ligado) { if (ligado) runCatching { foco.requestFocus() } }
    Column(
        Modifier.fillMaxWidth().padding(horizontal = Espaco.margem),
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(Espaco.sm),
    ) {
        Box(
            Modifier.fillMaxWidth().height(Altura.primaria)
                .offset(x = (10 * sin(deslocamento.value * Math.PI * 6)).dp)
                .background(Paleta.corpo, RoundedCornerShape(Raio.cartao))
                .border(1.dp, Paleta.borda, RoundedCornerShape(Raio.cartao))
                .clickable(remember { MutableInteractionSource() }, indication = null, enabled = ligado) { foco.requestFocus() }
                .padding(horizontal = Espaco.md),
            contentAlignment = Alignment.CenterStart,
        ) {
            if (entrada.texto.text.isEmpty()) Text(t("Letras e números"), style = estilo(Tipo.mono), color = Paleta.tintaMorta)
            EntradaDeSegredo(
                entrada.texto, t("Letras e números"), false, estilo(Tipo.mono).copy(color = Paleta.tinta), foco, Modifier.fillMaxWidth(),
                soDoSafe = true,
            ) { if (entrada.podeEnviar && ligado) aoCompletar() }
        }
        BotaoPrimario(t("Continuar"), ligado = ligado && entrada.podeEnviar) { aoCompletar() }
        if (aoUsarBiometria != null) BotaoTerciario(t("Usar a biometria")) { if (ligado) aoUsarBiometria() }
    }
}

/**
 * Ao escolher: trocar o tamanho do PIN novo entre 6 e 4 digitos, ou passar ao codigo com letras e numeros, opcional (pedido
 * do dono, 07/12/2026). Com o modo calculadora ligado, o codigo nao entra: a tela pede para desligar o modo antes, e nada e
 * desligado sozinho.
 */
@Composable
fun AlternarTipoDoPin(entrada: EntradaDoPin, ofereceQuatro: Boolean, ligado: Boolean = true, modifier: Modifier = Modifier) {
    Column(modifier, horizontalAlignment = Alignment.CenterHorizontally) {
        if (entrada.codigo) {
            BotaoTerciario(t("Usar PIN de números")) { if (ligado) entrada.escolher(6) }
        } else {
            // PIN de 4 digitos so com StrongBox (decisao do dono, 07/11/2026): sem ele, o botao nem aparece.
            if (ofereceQuatro || entrada.tamanho == 4) {
                BotaoTerciario(if (entrada.tamanho == 4) t("Usar PIN de 6 dígitos") else t("Usar PIN de 4 dígitos")) {
                    if (ligado) entrada.escolher(if (entrada.tamanho == 4) 6 else 4)
                }
            }
            BotaoTerciario(t("Usar letras e números")) {
                if (!ligado) return@BotaoTerciario
                if (app.escalibur.wallet.ui.App.estado.calculadora != "desligado") {
                    entrada.erro = t("Para usar letras e números, desligue antes o modo calculadora em Ajustes, Segurança. A calculadora só digita números.")
                } else {
                    entrada.escolherCodigo()
                }
            }
        }
    }
}
