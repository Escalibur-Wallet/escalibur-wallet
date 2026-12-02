package app.escalibur.wallet.ui.carteira

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.runtime.Stable
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeoutOrNull
import app.escalibur.wallet.ui.comp.BotaoDeAlerta
import app.escalibur.wallet.ui.comp.AlertaDoIos
import androidx.compose.foundation.layout.fillMaxSize
import app.escalibur.wallet.ui.principal.FolhaDoIos
import app.escalibur.wallet.ui.comp.ControleDaFolha
import app.escalibur.wallet.ui.comp.CabecalhoDaFolha
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectDragGesturesAfterLongPress
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.scale
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.zIndex
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.ui.receber.opcional
import app.escalibur.wallet.ui.App
import app.escalibur.wallet.ui.Carteira
import app.escalibur.wallet.ui.comp.Avisos
import app.escalibur.wallet.ui.comp.BotaoPrimario
import app.escalibur.wallet.ui.comp.BotaoSecundario
import app.escalibur.wallet.ui.comp.Icone
import app.escalibur.wallet.ui.comp.Icones
import app.escalibur.wallet.ui.comp.SeloDaRede
import app.escalibur.wallet.ui.comp.Transferencia
import app.escalibur.wallet.ui.principal.Navegacao
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Altura
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Raio
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import kotlin.math.roundToInt

/**
 * O desenho de uma carteira nas listas (o WalletGlyph do iOS): a carteira cheia (a de so observar
 * tambem) e o cadeado da passphrase. `simples`: so o icone, sem o fundo, um pouco maior e um pouco
 * acima do centro (a lista de Carteiras nos Ajustes).
 */
@Composable
fun GlifoDaCarteira(carteira: Carteira, tamanho: androidx.compose.ui.unit.Dp = 36.dp, selecionada: Boolean = false, simples: Boolean = false) {
    Box(Modifier.size(tamanho)) {
        Box(Modifier.size(tamanho).clip(RoundedCornerShape(if (tamanho <= 24.dp) 6.dp else Raio.cartao)).background(if (simples) Color.Transparent else Paleta.trilho),
            contentAlignment = Alignment.Center) {
            Icone(Icones.carteiraCheia, if (selecionada) Paleta.tinta else Paleta.tintaApagada, tamanho = tamanho * (if (simples) 0.62f else 0.5f),
                  Modifier.offset(y = if (simples) (-1).dp else 0.dp))
        }
        if (carteira.temPassphrase) {
            Box(
                // Um pouco para fora do canto, como no iOS.
                Modifier.align(Alignment.BottomEnd).offset(tamanho * 0.12f, tamanho * 0.12f).size(tamanho * 0.44f).clip(CircleShape).background(Paleta.controle)
                    .border(2.dp, Paleta.vazio, CircleShape),
                contentAlignment = Alignment.Center,
            ) { Icone(Icones.cadeadoCheio, Paleta.tinta, tamanho = tamanho * 0.22f) }
        }
    }
}

/**
 * Reordenar as carteiras (o WalletReorder do iOS): segurar uma linha e arrastar. As outras abrem
 * espaco enquanto ela anda, e soltar grava a ordem nova nos metadados cifrados.
 */
@Stable
class OrdemDasCarteiras(private val escopo: kotlinx.coroutines.CoroutineScope) {
    var ordem by mutableStateOf<List<Carteira>>(emptyList())
    var arrastando by mutableStateOf<String?>(null)
        private set
    var deslocamento by mutableFloatStateOf(0f)
        private set
    var alturaDaLinha = 1f

    private val origem get() = ordem.indexOfFirst { it.id == arrastando }

    fun alvo(): Int = (origem + (deslocamento / alturaDaLinha).roundToInt()).coerceIn(0, ordem.lastIndex)

    /** Quanto uma linha que nao esta sendo arrastada desce ou sobe para abrir espaco. */
    fun abre(indice: Int): Float {
        val de = origem
        if (de < 0) return 0f
        val para = alvo()
        return when {
            de < para && indice in (de + 1)..para -> -alturaDaLinha
            de > para && indice in para until de -> alturaDaLinha
            else -> 0f
        }
    }

    fun comecar(id: String) { arrastando = id; deslocamento = 0f }
    fun mover(dy: Float) { deslocamento += dy }

    fun soltar() {
        val de = origem
        val para = if (de >= 0) alvo() else -1
        if (de >= 0 && para != de) {
            val nova = ordem.toMutableList().apply { add(para, removeAt(de)) }
            ordem = nova
            escopo.launch { runCatching { App.aplicar(Api.objeto("carteira.ordenar", JSONObject().put("ids", JSONArray(nova.map { it.id })))) } }
        }
        arrastando = null
        deslocamento = 0f
    }
}

@Composable
fun rememberOrdemDasCarteiras(carteiras: List<Carteira>): OrdemDasCarteiras {
    val escopo = rememberCoroutineScope()
    val ordem = remember { OrdemDasCarteiras(escopo) }
    ordem.alturaDaLinha = with(LocalDensity.current) { Altura.linha.toPx() }
    // So quando a lista do nucleo muda: a ordem nova fica na tela enquanto o nucleo grava.
    remember(carteiras) { ordem.ordem = carteiras }
    return ordem
}

/** Uma linha da lista de carteiras que da para arrastar (o walletReorder do iOS). */
@Composable
fun Modifier.arrastavel(ordem: OrdemDasCarteiras, carteira: Carteira, indice: Int): Modifier {
    val haptico = LocalHapticFeedback.current
    val esta = ordem.arrastando == carteira.id
    val desliza by animateFloatAsState(if (esta) 0f else ordem.abre(indice), spring(dampingRatio = 0.85f, stiffness = 440f), label = "abre")
    val escala by animateFloatAsState(if (esta) 1.03f else 1f, spring(dampingRatio = 0.8f, stiffness = 440f), label = "escala")
    val sombra by animateFloatAsState(if (esta) 1f else 0f, label = "sombra")
    return this
        .zIndex(if (esta) 1f else 0f)
        .graphicsLayer {
            translationY = if (esta) ordem.deslocamento else desliza
            scaleX = escala
            scaleY = escala
        }
        .shadow((16 * sombra).dp, RectangleShape, clip = false, ambientColor = Color.Black.copy(alpha = 0.35f), spotColor = Color.Black.copy(alpha = 0.35f))
        .pointerInput(carteira.id) {
            detectDragGesturesAfterLongPress(
                onDragStart = {
                    ordem.comecar(carteira.id)
                    haptico.performHapticFeedback(HapticFeedbackType.LongPress)
                },
                onDrag = { mudanca, arraste ->
                    mudanca.consume()
                    val antes = ordem.alvo()
                    ordem.mover(arraste.y)
                    if (ordem.alvo() != antes) haptico.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                },
                onDragEnd = { ordem.soltar() },
                onDragCancel = { ordem.soltar() },
            )
        }
}

/** A linha de baixo de cada carteira na lista. */
fun subtituloDaCarteira(carteira: Carteira): String = when {
    carteira.observacao -> t("Só observar · %@", Redes.rede(carteira.contas.firstOrNull()?.first ?: "")?.nome ?: "")
    !carteira.palavrasConfirmadas -> t("Palavras não confirmadas")
    !carteira.passphraseConfirmada -> t("Passphrase não conferida")
    carteira.contas.size == 1 -> t("%lld palavras · 1 rede", carteira.palavras ?: 12)
    else -> t("%lld palavras · %lld redes", carteira.palavras ?: 12, carteira.contas.size)
}

/**
 * As carteiras deste app: tocar escolhe, o lapis renomeia, o copiar abre os enderecos por rede.
 * Segurar uma linha e arrastar muda a ordem.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SeletorDeCarteiras(aoFechar: () -> Unit) {
    val escopo = rememberCoroutineScope()
    val controleDaFolha = remember { ControleDaFolha() }
    val haptico = LocalHapticFeedback.current
    val estado = App.estado
    var renomeando by remember { mutableStateOf<Carteira?>(null) }
    // So o id: a folha le a carteira do estado a cada desenho, e a marca que chega com ela aberta tira o endereco (rodada 8).
    var copiando by remember { mutableStateOf<String?>(null) }
    // A linha com o apagar a mostra, e a carteira no popup de apagar.
    var aberta by remember { mutableStateOf<String?>(null) }
    var apagando by remember { mutableStateOf<Carteira?>(null) }
    val ordem = rememberOrdemDasCarteiras(estado.carteiras)

    fun fechar(depois: () -> Unit = {}) {
        controleDaFolha.depois = depois
        controleDaFolha.fechar()
    }

    // Na metade da tela, a lista rola; a folha cresce pela alca ou pelo cabecalho (pedido do dono, 08/11/2026).
    FolhaDoIos(aoFechar = { aoFechar(); controleDaFolha.depois?.invoke(); controleDaFolha.depois = null }, media = true, rolaNaMedia = true) { fecharFolha ->
        controleDaFolha.fechar = fecharFolha
        // O fundo da folha de copiar endereco (pedido do dono, 24/10/2026).
        Column(Modifier.fillMaxSize().background(Paleta.vazio).navigationBarsPadding()) {
            CabecalhoDaFolha(t("Carteiras"), { fechar() })
            // A lista ocupa o meio e o botao fica no rodape, como no iOS.
            Column(Modifier.weight(1f).verticalScroll(rememberScrollState(), enabled = ordem.arrastando == null).padding(top = Espaco.md)) {
                ordem.ordem.forEachIndexed { indice, carteira ->
                    val selecionada = carteira.id == estado.selecionada || (estado.selecionada == null && indice == 0)
                    val esta = ordem.arrastando == carteira.id
                    LinhaQueApaga(carteira.id, aberta, { aberta = it }, { apagando = carteira }, Modifier.zIndex(if (esta) 1f else 0f), superficie = Paleta.vazio) {
                    Row(
                        Modifier.fillMaxWidth().height(Altura.linha)
                            .arrastavel(ordem, carteira, indice)
                            .background(if (selecionada || esta) Paleta.trilho else Paleta.vazio)
                            .clickable {
                                escopo.launch { runCatching { App.aplicar(Api.objeto("carteira.selecionar", JSONObject().put("id", carteira.id))) } }
                                fechar()
                            }
                            .padding(horizontal = Espaco.margem),
                        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
                    ) {
                        GlifoDaCarteira(carteira, selecionada = selecionada)
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(carteira.nome, style = estilo(Tipo.linha), color = Paleta.tinta, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text(subtituloDaCarteira(carteira), style = estilo(Tipo.nota),
                                 color = if (!carteira.temCopia && !carteira.observacao) Paleta.cautela else Paleta.tintaSuave, maxLines = 1)
                        }
                        if (selecionada) Icone(Icones.visto, Paleta.tinta, tamanho = 15.dp)
                        // Copiar so depois da copia conferida, como o Receber (revisao de seguranca de
                        // 24/10/2026): com a passphrase ou as palavras sem conferir, o saldo recebido
                        // num endereco que talvez nao se reabra se perde. A de so observar copia sempre.
                        if (carteira.contas.isNotEmpty() && (carteira.temCopia || carteira.observacao)) {
                            Box(Modifier.size(width = 36.dp, height = Altura.toque).clickable { copiando = carteira.id }, contentAlignment = Alignment.Center) {
                                Icone(Icones.copiar, Paleta.tintaSuave, tamanho = 17.dp, descricao = t("Copiar endereço de %@", carteira.nome))
                            }
                        }
                        Box(Modifier.size(Altura.toque).clickable { renomeando = carteira }, contentAlignment = Alignment.Center) {
                            Icone(Icones.lapis, Paleta.tintaSuave, tamanho = 15.dp, descricao = t("Editar o nome de %@", carteira.nome))
                        }
                    }
                    }
                }
                if (ordem.ordem.size > 1) {
                    Text(t("Segure uma carteira e arraste para mudar a ordem."), style = estilo(Tipo.nota), color = Paleta.tintaApagada,
                         modifier = Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.sm))
                }
            }
            BotaoPrimario(t("Adicionar carteira"), Modifier.padding(horizontal = Espaco.margem).padding(bottom = Espaco.xs)) {
                fechar { Navegacao.cobrir { AdicionarCarteira(primeira = false) { Navegacao.fechar() } } }
            }
        }
    }

    renomeando?.let { carteira -> Renomear(carteira) { renomeando = null } }
    apagando?.let { carteira ->
        TelaDeRemover(carteira) { confirmou ->
            apagando = null
            if (confirmou) escopo.launch { RemocaoDeCarteira.remover(carteira) }
        }
    }
    copiando?.let { id -> estado.carteiras.firstOrNull { it.id == id }?.let { carteira -> CopiarEndereco(carteira) { copiando = null } } }
}

@Composable
private fun Renomear(carteira: Carteira, aoFechar: () -> Unit) {
    val escopo = rememberCoroutineScope()
    var nome by remember { mutableStateOf(carteira.nome) }
    fun salvar() {
        // Sem controle nem caractere invisivel, ate 40: o mesmo saneamento dos nomes de envelope.
        val limpo = nome.filter { !it.isISOControl() && Character.getType(it) != Character.FORMAT.toInt() }.trim().take(40)
        escopo.launch {
            if (limpo.isNotEmpty()) runCatching { App.aplicar(Api.objeto("carteira.renomear", JSONObject().put("id", carteira.id).put("nome", limpo))) }
            aoFechar()
        }
    }
    AlertaDoIos(
        t("Nome da carteira"), t("Só aparece neste celular."),
        cancelar = BotaoDeAlerta(t("Cancelar"), acao = aoFechar),
        acoes = listOf(BotaoDeAlerta(t("Salvar"), ligado = nome.isNotBlank()) { salvar() }),
        aoFechar = aoFechar,
    ) {
        Box(
            Modifier.padding(top = Espaco.xs).fillMaxWidth().height(40.dp).background(Paleta.vazio, RoundedCornerShape(Raio.trilho))
                .padding(horizontal = Espaco.sm),
            contentAlignment = Alignment.CenterStart,
        ) {
            BasicTextField(
                nome, { nome = it.take(40) }, singleLine = true, textStyle = estilo(Tipo.corpo).copy(color = Paleta.tinta),
                cursorBrush = SolidColor(Paleta.acento), keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Sentences),
                modifier = Modifier.fillMaxWidth(),
            )
        }
    }
}

/**
 * Copiar o endereco da carteira (o CopyAddressSheet do iOS): as redes EVM numa linha so (o mesmo
 * endereco), e cada rede com endereco proprio, com o icone, o nome e o comeco e o fim do endereco.
 * Copiar marca o visto, fecha e mostra o aviso.
 */
/**
 * O endereco que pode ser copiado agora, conferido no nucleo na hora do toque e na carteira gravada: a tela pode estar um passo
 * atras da marca de outra chave (rodada 8 da auditoria 8). Nulo quando alguma das redes tem a marca, ou o endereco mudou.
 */
suspend fun enderecoParaCopiar(carteira: String, redes: List<String>, esperou: Boolean = false): String? = runCatching {
    Api.objeto("carteira.enderecoParaCopiar", JSONObject().put("id", carteira).put("redes", JSONArray(redes)).put("esperou", esperou))
        .opcional("endereco")
}.getOrNull()

/**
 * As redes ainda nao lidas da carteira em uso, conferidas ao abrir o Copiar endereco ou os Enderecos dos Ajustes: `aoEsperar` vem
 * com a resposta, ou depois de ate 3 s sem ela, e a rede ainda nao lida passa a mostrar o endereco, com o aviso; a conferencia
 * repete a cada 15 s enquanto a tela estiver aberta e faltar alguma (decisao do dono, 29/11/2026), como no iOS. So a carteira
 * escolhida e consultada: a outra mostra so as redes ja lidas, como antes.
 */
suspend fun conferirNaoLidas(carteira: String, aoEsperar: () -> Unit) = coroutineScope {
    if (App.estado.carteira?.id != carteira) return@coroutineScope
    val pedido = JSONObject().put("id", carteira)
    val inicio = android.os.SystemClock.elapsedRealtime()
    val conferencia = async { runCatching { Api.objeto("receber.conferirNaoLidas", pedido) } }
    val resultado = withTimeoutOrNull(3_000) { conferencia.await() }
    // A que nao foi ate o fim (a pausa) nao libera na hora: espera os 3 s, como o Receber.
    if (resultado?.isFailure == true) delay((3_000 - (android.os.SystemClock.elapsedRealtime() - inicio)).coerceAtLeast(0))
    aoEsperar()
    conferencia.await()
    while (true) {
        val atual = App.estado.carteira?.takeIf { it.id == carteira } ?: break
        val faltam = atual.naoLidas - App.estado.redesDesligadas - atual.outroControle - atual.marcadaEmOutra -
            (if (atual.tronOutraChave) setOf("tron") else emptySet())
        if (faltam.isEmpty()) break
        delay(15_000)
        runCatching { Api.objeto("receber.conferirNaoLidas", pedido) }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CopiarEndereco(carteira: Carteira, aoFechar: () -> Unit) {
    val contexto = LocalContext.current
    val escopo = rememberCoroutineScope()
    val controleDaFolha = remember { ControleDaFolha() }
    // A lista das redes EVM aberta, e o endereco que acabou de ser copiado.
    var abertas by remember { mutableStateOf(false) }
    var copiado by remember { mutableStateOf<String?>(null) }
    var conferindo by remember { mutableStateOf(false) }
    // Passou a espera da conferencia ao abrir (ate 3 s): a rede ainda nao lida tambem mostra o endereco, com o aviso (decisao do
    // dono, 29/11/2026), como no iOS.
    var esperou by remember { mutableStateOf(false) }
    LaunchedEffect(carteira.id) { conferirNaoLidas(carteira.id) { esperou = true } }
    val redes = Redes.todas
    // O endereco EVM e o mesmo em todas as redes EVM: com outra chave ou contrato no controle em qualquer uma, o atalho de
    // "todas as redes EVM" sai, e o Receber de cada rede diz qual recebe (auditoria 8, 14/11/2026), como no iOS.
    // So o que copia agora: a rede ja lida para outra chave no controle, ou a ainda nao lida depois da espera (decisao do dono,
    // 29/11/2026), e nenhum endereco que outra carteira deste celular tem marcado (15/11/2026), como no iOS. O toque confere de
    // novo no nucleo.
    // So as redes ligadas: a desligada nao e conferida, e seguraria para sempre a linha das EVM (revisao de seguranca de
    // 15/11/2026), como no iOS.
    val desligadas = App.estado.redesDesligadas
    val todasEvm = redes.filter { it.familia == "evm" && carteira.endereco(it.id) != null && it.id !in desligadas }
        .takeIf { lista -> lista.none { it.id in carteira.outroControle || it.id in carteira.marcadaEmOutra } } ?: emptyList()
    val evm = todasEvm.takeIf { lista -> esperou || lista.none { it.id in carteira.naoLidas } } ?: emptyList()
    var pendente = todasEvm.isNotEmpty() && evm.isEmpty()
    val outras = buildList {
        val vistos = evm.mapNotNull { carteira.endereco(it.id) }.toMutableSet()
        for (rede in redes) {
            if (rede.familia == "evm" || rede.id in desligadas) continue
            // A conta da Tron com outra chave no controle fica de fora (auditoria de 31/10/2026).
            if (rede.familia == "tron" && carteira.tronOutraChave) continue
            if (rede.id in carteira.outroControle || rede.id in carteira.marcadaEmOutra) continue
            val endereco = carteira.endereco(rede.id) ?: continue
            if (rede.id in carteira.naoLidas && !esperou) {
                pendente = true
                continue
            }
            if (vistos.add(endereco)) add(rede to endereco)
        }
    }

    fun copiar(titulo: String, endereco: String, redes: List<String>) {
        if (copiado != null || conferindo) return
        conferindo = true
        escopo.launch {
            // Conferido no nucleo na hora do toque: com a marca que acabou de chegar, nada copia, e a linha sai com o estado novo.
            // O visto so depois do ok (rodada 9).
            val ok = enderecoParaCopiar(carteira.id, redes, esperou) == endereco
            conferindo = false
            if (!ok) return@launch
            copiado = endereco
            // A so de observar pela copia comum e com o aviso comum, nunca os do Receber, que tratam o endereco como do dono
            // (revisao de 02/12/2026), como no iOS.
            if (carteira.observacao) {
                Transferencia.copiar(contexto, endereco)
                controleDaFolha.depois = { Avisos.mostrar(t("Endereço copiado")) }
            } else {
                Transferencia.copiarEndereco(contexto, endereco, carteira.id, redes.first())
                controleDaFolha.depois = { Avisos.mostrar(t("Endereço %@ copiado. Depois de colar, confira o endereço inteiro, inclusive o meio.", titulo)) }
            }
            delay(450)
            controleDaFolha.fechar()
        }
    }

    FolhaDoIos(aoFechar = { aoFechar(); controleDaFolha.depois?.invoke(); controleDaFolha.depois = null }, media = true) { fecharFolha ->
        controleDaFolha.fechar = fecharFolha
        Column(Modifier.fillMaxSize().background(Paleta.vazio).navigationBarsPadding()) {
            CabecalhoDaFolha(t("Copiar endereço"), { controleDaFolha.fechar() })
            Text(t("Escolha a rede. Depois de colar, confira o endereço inteiro, inclusive o meio."), style = estilo(Tipo.nota), color = Paleta.tintaSuave,
                 modifier = Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.xs))
            if (carteira.observacao) {
                // O endereco observado nao e do dono: o aviso da recusa do Receber antes de qualquer copia (revisao de 02/12/2026).
                app.escalibur.wallet.ui.comp.Faixa(
                    app.escalibur.wallet.ui.comp.TipoDeFaixa.cautela, t("Carteira só de observação"),
                    Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.sm),
                    mensagem = t("Este app não tem a chave deste endereço: o que chegar aqui não sai por este app. Se alguém pediu para você observar um endereço e depositar nele, é golpe."),
                )
            }
            Column(Modifier.verticalScroll(rememberScrollState()).padding(horizontal = Espaco.margem, vertical = Espaco.md),
                   verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                if (evm.isNotEmpty()) {
                    val endereco = carteira.endereco(evm.first().id)!!
                    val titulo = t("Ethereum e redes EVM")
                    val destaque = emDestaque(evm)
                    val giro by animateFloatAsState(if (abertas) 180f else 0f, label = "seta")
                    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(Raio.cartao)).background(Paleta.corpo).padding(start = Espaco.md, end = Espaco.xs)) {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                            // Tocar na linha abre as redes que usam este endereco; copiar fica no botao da direita.
                            Row(Modifier.weight(1f).heightIn(min = 64.dp).clickable(remember { MutableInteractionSource() }, null) { abertas = !abertas },
                                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                                // Tres redes sobrepostas, lidas da direita para a esquerda: a BNB Chain na ponta, por cima.
                                Box(Modifier.size(48.dp, 36.dp), contentAlignment = Alignment.CenterStart) {
                                    destaque.take(3).reversed().forEachIndexed { indice, rede ->
                                        SeloDaRede(rede.id, rede.coingecko, 24.dp, Paleta.corpo, Modifier.offset(x = 12.dp * indice))
                                    }
                                }
                                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                    Text(titulo, style = estilo(Tipo.linha), color = Paleta.tinta, maxLines = 1)
                                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                                        Text(nomesDasRedes(destaque), style = estilo(Tipo.nota), color = Paleta.tintaApagada, maxLines = 1,
                                             overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
                                        Icone(Icones.abaixo, Paleta.tintaApagada, tamanho = 10.dp, Modifier.rotate(giro))
                                    }
                                    Text(carteira.curto(evm.first().id) ?: "", style = estilo(Tipo.nota), color = Paleta.tintaSuave, maxLines = 1)
                                    if (evm.any { it.id in carteira.naoLidas }) AvisoSemConferencia()
                                }
                            }
                            Box(Modifier.size(Altura.toque).clickable { copiar(titulo, endereco, evm.map { it.id }) }, contentAlignment = Alignment.Center) {
                                MarcaDeCopiar(copiado == endereco, t("Copiar endereço %@", titulo))
                            }
                        }
                        AnimatedVisibility(abertas, enter = fadeIn() + expandVertically(expandFrom = Alignment.Top),
                                           exit = fadeOut() + shrinkVertically(shrinkTowards = Alignment.Top)) {
                            Column(Modifier.padding(top = Espaco.xs, bottom = Espaco.md), verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                                for (par in destaque.chunked(2)) {
                                    Row(horizontalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                                        for (rede in par) {
                                            Row(Modifier.weight(1f), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                                SeloDaRede(rede.id, rede.coingecko, 18.dp, Paleta.corpo)
                                                Text(rede.nome, style = estilo(Tipo.nota), color = Paleta.tintaSuave, maxLines = 1)
                                            }
                                        }
                                        if (par.size == 1) Spacer(Modifier.weight(1f))
                                    }
                                }
                            }
                        }
                    }
                }
                for ((rede, endereco) in outras) {
                    Row(
                        Modifier.fillMaxWidth().heightIn(min = 64.dp).clip(RoundedCornerShape(Raio.cartao)).background(Paleta.corpo)
                            .clickable { copiar(rede.nome, endereco, listOf(rede.id)) }.padding(horizontal = Espaco.md),
                        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
                    ) {
                        Box(Modifier.size(48.dp, 36.dp), contentAlignment = Alignment.CenterStart) {
                            SeloDaRede(rede.id, rede.coingecko, 36.dp, Paleta.corpo)
                        }
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(rede.nome, style = estilo(Tipo.linha), color = Paleta.tinta, maxLines = 1)
                            Text(carteira.curto(rede.id) ?: "", style = estilo(Tipo.nota), color = Paleta.tintaSuave, maxLines = 1)
                            if (rede.id in carteira.naoLidas) AvisoSemConferencia()
                        }
                        Spacer(Modifier.width(Espaco.xs))
                        MarcaDeCopiar(copiado == endereco, null)
                    }
                }
                if (pendente) {
                    Text(t("As redes que o app ainda não conferiu aparecem aqui depois da conferência."), style = estilo(Tipo.nota),
                         color = Paleta.tintaApagada, modifier = Modifier.padding(top = Espaco.xs))
                }
            }
        }
    }
}

/** A rede mostrada sem a resposta dela (sem internet ou com o RPC fora): o endereco aparece, com este aviso (decisao do dono,
 * 29/11/2026). O mesmo nas tres telas (Receber, Copiar endereco, Enderecos dos Ajustes): mudar aqui muda as tres. */
@Composable
fun AvisoSemConferencia(modificador: Modifier = Modifier) {
    Text(t("O app não conseguiu conferir esta conta na rede agora. Se esta frase veio de outra pessoa, não deposite antes de conferir."), style = estilo(Tipo.nota), color = Paleta.cautela,
         modifier = modificador)
}

/** O copiar, que vira o visto verde quando copia (o symbolEffect replace do iOS). */
@Composable
private fun MarcaDeCopiar(copiado: Boolean, descricao: String?) {
    AnimatedContent(copiado, transitionSpec = {
        (fadeIn(tween(180)) + scaleIn(tween(220), 0.6f)) togetherWith (fadeOut(tween(120)) + scaleOut(tween(150), 0.6f))
    }, label = "copiado") { feito ->
        if (feito) Icone(Icones.visto, Paleta.alta, tamanho = 15.dp, descricao = descricao)
        else Icone(Icones.copiar, Paleta.tintaSuave, tamanho = 18.dp, descricao = descricao)
    }
}

/**
 * As redes EVM em destaque na linha das EVM, nesta ordem: BNB Chain, Ethereum e Base (pedido do
 * dono, 17/10/2026). As outras seguem na ordem de sempre.
 */
private val evmEmDestaque = listOf("bnb", "ethereum", "base")

private fun emDestaque(redes: List<Redes.Rede>): List<Redes.Rede> =
    evmEmDestaque.mapNotNull { id -> redes.firstOrNull { it.id == id } } + redes.filter { it.id !in evmEmDestaque }

/** Duas no texto e "e mais N": com a terceira, a linha quebrava. */
private fun nomesDasRedes(redes: List<Redes.Rede>): String {
    val mostradas = redes.take(2).joinToString(", ") { it.nome }
    val resto = redes.size - 2
    return if (resto > 0) t("%@ e mais %lld", mostradas, resto) else mostradas
}
