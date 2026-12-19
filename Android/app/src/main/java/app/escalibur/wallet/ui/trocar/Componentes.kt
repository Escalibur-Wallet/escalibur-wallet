package app.escalibur.wallet.ui.trocar

import kotlin.math.roundToInt
import androidx.compose.ui.draw.rotate
import app.escalibur.wallet.ui.principal.Navegacao
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.foundation.layout.fillMaxSize
import app.escalibur.wallet.ui.principal.FolhaDoIos
import app.escalibur.wallet.ui.principal.LocalAlturaDaFolha
import androidx.compose.ui.layout.onSizeChanged
import app.escalibur.wallet.ui.comp.ControleDaFolha
import app.escalibur.wallet.ui.comp.CabecalhoDaFolha
import app.escalibur.wallet.ui.carteira.TipoDeSelo
import app.escalibur.wallet.ui.comp.Girando
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.ui.graphics.graphicsLayer
import app.escalibur.wallet.ui.comp.TextoNumerico
import app.escalibur.wallet.ui.comp.movimentoReduzido
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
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
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.FilterQuality
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.escalibur.wallet.ui.Formato
import app.escalibur.wallet.ui.carteira.SeloDeToken
import app.escalibur.wallet.ui.comp.Aceite
import app.escalibur.wallet.ui.comp.Esqueleto
import app.escalibur.wallet.ui.comp.Icone
import app.escalibur.wallet.ui.comp.Icones
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import app.escalibur.wallet.ui.comp.LogoDaMoeda
import app.escalibur.wallet.ui.comp.Logos
import app.escalibur.wallet.ui.comp.SeloDaRede
import app.escalibur.wallet.ui.comp.toqueDeSelecao
import app.escalibur.wallet.ui.receber.CampoDeBusca
import app.escalibur.wallet.ui.receber.AtivoRecebivel
import app.escalibur.wallet.ui.receber.opcional
import app.escalibur.wallet.ui.receber.ehContrato
import app.escalibur.wallet.ui.receber.lembrarBuscaPorContrato
import app.escalibur.wallet.ui.receber.linhasDoContrato
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Altura
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Raio
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.input.OffsetMapping
import androidx.compose.ui.text.input.TransformedText
import androidx.compose.ui.text.input.VisualTransformation
import kotlinx.coroutines.launch
import org.json.JSONObject

/**
 * O saldo ainda pode mudar (as ordens abertas desta carteira ainda nao foram lidas): as setas circulares girando depois da linha do
 * saldo, no lugar do texto "lendo ordens abertas" (pedido do dono, 14/12/2026, o `BalanceUpdatingMark` do iOS). Na altura das
 * maiusculas da nota, na cor apagada; parado com as animacoes desligadas. O TalkBack diz "Lendo as ordens abertas".
 */
@Composable
internal fun SaldoLendoOrdens(modifier: Modifier = Modifier) {
    val parado = movimentoReduzido()
    val giro = if (!parado) {
        rememberInfiniteTransition(label = "lendoOrdens").animateFloat(
            0f, 360f, infiniteRepeatable(tween(1200, easing = LinearEasing)), label = "giro",
        ).value
    } else 0f
    val descricao = t("Lendo as ordens abertas")
    Icone(Icones.setasGirando, Paleta.tintaApagada, tamanho = 12.dp,
          modifier = modifier.rotate(giro).semantics { contentDescription = descricao })
}

/** Caixa de valor: "Voce paga", "Voce vende" e "Voce recebe". */
@Composable
internal fun CaixaDeValor(
    titulo: String, ativo: AtivoDaTroca?, texto: String, dica: String, saldo: String?, emMoeda: String?, passou: Boolean,
    carregando: Boolean, calculado: Boolean, aoDigitar: (String) -> Unit, aoEscolher: () -> Unit, aoFracao: ((Double) -> Unit)?,
    aoFoco: ((Boolean) -> Unit)? = null, editavel: Boolean = true,
    /** O valor e uma estimativa enquanto a cotacao nova nao chega: apagado e pulsando, com o "Recalculando" embaixo. */
    recalculando: Boolean = false,
    /** O saldo ainda pode mudar (as ordens abertas desta carteira ainda nao foram lidas): a linha leva o indicador girando. */
    lendoOrdens: Boolean = false,
    /** c-222: uma linha curta embaixo do valor, no mesmo estilo apagado do "≈ R$" (o "Max" da ordem limite ja sem a taxa). */
    nota: String? = null,
) {
    var focado by remember { mutableStateOf(false) }
    // A porcentagem do saldo, de 0 a 100, na regua que abre na seta ao lado do "Máx" (como no iOS).
    var reguaAberta by remember { mutableStateOf(false) }
    var porcento by remember { mutableIntStateOf(0) }
    // O pulso da estimativa: a opacidade vai e volta devagar. Com as animacoes desligadas, so apagado.
    val parado = movimentoReduzido()
    val pulso = rememberInfiniteTransition(label = "recalculando").animateFloat(
        0.95f, 0.6f, infiniteRepeatable(tween(700, easing = FastOutSlowInEasing), RepeatMode.Reverse), label = "pulso",
    )
    val forma = RoundedCornerShape(Raio.cartao)
    Column(
        Modifier.fillMaxWidth().clip(forma).background(Paleta.corpo).border(1.dp, Paleta.borda, forma).padding(Espaco.md),
        verticalArrangement = Arrangement.spacedBy(Espaco.xs),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(titulo, style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.weight(1f))
            if (saldo != null) {
                Text(saldo, style = estilo(Tipo.nota), color = if (passou) Paleta.baixa else Paleta.tintaSuave, maxLines = 1)
                if (lendoOrdens) SaldoLendoOrdens(Modifier.padding(start = 5.dp))
            }
        }
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
            Box(Modifier.weight(1f)) {
                val tamanho = if (texto.length <= 10) 30.sp else (30f * 10 / texto.length).coerceAtLeast(16f).sp
                val estiloDoValor = TextStyle(
                    fontSize = tamanho, fontWeight = FontWeight.Bold, fontFeatureSettings = "tnum",
                    color = when {
                        passou -> Paleta.baixa
                        calculado -> Paleta.tinta.copy(alpha = 0.92f)
                        else -> Paleta.tinta
                    },
                )
                if (carregando && texto.isEmpty()) {
                    Box(Modifier.height(40.dp), contentAlignment = Alignment.CenterStart) { Esqueleto(120.dp, 22.dp) }
                } else {
                    // O valor que veio do app (a cotacao), sem o teclado nele: os digitos rolam quando
                    // ele muda, como no iOS; o campo fica por baixo, para o toque cair nele.
                    val rolando = calculado && editavel && !focado && texto.isNotEmpty() && !passou
                    if (texto.isEmpty()) Text(dica, style = estiloDoValor.copy(color = Paleta.tintaMorta), maxLines = 1)
                    if (editavel) CampoDeNumero(texto, if (rolando) estiloDoValor.copy(color = Color.Transparent) else estiloDoValor,
                                                Modifier.fillMaxWidth().onFocusChanged { focado = it.isFocused; aoFoco?.invoke(it.isFocused) },
                                                casas = ativo?.casas, aoDigitar = aoDigitar)
                    else Text(MilharNaTela.agrupado(texto), style = estiloDoValor, maxLines = 1)
                    if (rolando) {
                        // Com o milhar da regiao, como o campo mostra ao digitar.
                        TextoNumerico(MilharNaTela.agrupado(texto), estiloDoValor, if (recalculando) Paleta.tintaSuave else estiloDoValor.color,
                                      Modifier.graphicsLayer { alpha = if (!recalculando) 1f else if (parado) 0.7f else pulso.value },
                                      texto.replace(Formato.decimal, ".").toDoubleOrNull())
                    }
                }
            }
            PilulaDoToken(ativo, aoEscolher)
        }
        // A linha de baixo fica sempre, mesmo vazia, como no iOS: as caixas tem a mesma altura.
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.xs)) {
            // O texto que o leitor nao entende: a linha diz o que fazer, em vez do botao morto sem explicacao (como no iOS).
            val erro = if (editavel && (!calculado || focado)) ativo?.let { EntradaDeNumero.nota(texto, it.casas) } else null
            if (erro != null) {
                Text(erro, style = estilo(Tipo.nota), color = Paleta.baixa, modifier = Modifier.weight(1f))
            } else {
                Text(emMoeda ?: " ", style = estilo(Tipo.nota), color = if (texto.isEmpty()) Paleta.tintaApagada else Paleta.tintaSuave,
                     modifier = Modifier.weight(1f), maxLines = 1)
            }
            if (recalculando) {
                Text(t("Recalculando"), style = estilo(Tipo.nota), color = Paleta.tintaApagada, maxLines = 1,
                     modifier = Modifier.graphicsLayer { alpha = if (parado) 0.7f else pulso.value })
            }
            if (aoFracao != null) {
                for ((rotulo, fracao) in listOf("25%" to 0.25, "50%" to 0.5, t("Máx") to 1.0)) {
                    Box(
                        Modifier.height(28.dp).clip(CircleShape).background(Paleta.trilho).clickable {
                            porcento = (fracao * 100).toInt()
                            aoFracao(fracao)
                        }.padding(horizontal = Espaco.xs),
                        contentAlignment = Alignment.Center,
                    ) { Text(rotulo, style = estilo(Tipo.rotulo), color = Paleta.tintaSuave) }
                }
                Box(
                    Modifier.size(28.dp).clip(CircleShape).background(Paleta.trilho)
                        .clickable(onClickLabel = if (reguaAberta) t("Fechar a porcentagem do saldo") else t("Escolher a porcentagem do saldo")) {
                            reguaAberta = !reguaAberta
                        },
                    contentAlignment = Alignment.Center,
                ) { Icone(Icones.abaixo, Paleta.tintaSuave, tamanho = 11.dp, modifier = Modifier.rotate(if (reguaAberta) 180f else 0f)) }
            }
        }
        if (nota != null) Text(nota, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
        if (aoFracao != null && reguaAberta) {
            ReguaDePorcento(porcento) { novo ->
                porcento = novo
                aoFracao(novo / 100.0)
            }
        }
    }
}

/** A regua de 0 a 100% do saldo, de um em um: so chama quando o numero inteiro muda. Trilho e bolinha proprios, como no Enviar. */
@Composable
private fun ReguaDePorcento(porcento: Int, aoMudar: (Int) -> Unit) {
    val toque = toqueDeSelecao()
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
        BoxWithConstraints(
            Modifier.weight(1f).height(Altura.toque)
                .pointerInput(porcento) {
                    detectTapGestures { ponto ->
                        val novo = (ponto.x / size.width * 100).roundToInt().coerceIn(0, 100)
                        if (novo != porcento) { toque(); aoMudar(novo) }
                    }
                }
                .pointerInput(Unit) {
                    var ultimo = -1
                    detectHorizontalDragGestures(onDragEnd = { ultimo = -1 }) { mudanca, _ ->
                        val novo = (mudanca.position.x / size.width * 100).roundToInt().coerceIn(0, 100)
                        if (novo != ultimo) { ultimo = novo; aoMudar(novo) }
                    }
                },
            contentAlignment = Alignment.CenterStart,
        ) {
            val bolinha = 24.dp
            val fracao = porcento / 100f
            Box(Modifier.fillMaxWidth().height(4.dp).clip(CircleShape).background(Paleta.trilho))
            Box(Modifier.fillMaxWidth(fracao).height(4.dp).clip(CircleShape).background(Paleta.tinta))
            Box(Modifier.offset(x = (maxWidth - bolinha) * fracao).size(bolinha).clip(CircleShape).background(Paleta.tinta))
        }
        Text("$porcento%", style = estilo(Tipo.rotulo).copy(fontFeatureSettings = "tnum"), color = Paleta.tinta, textAlign = TextAlign.End,
             modifier = Modifier.width(44.dp))
    }
}

/**
 * A regra do campo de numero da troca, da ordem limite e da ponte (pentest final de 07/12/2026), a mesma do iOS
 * (`TradeAmountInput`, no nucleo): o que o dono ve no campo e exatamente o que o leitor le (`Formato.lerQuantidade`).
 *
 * O texto guardado e "limpo" (so algarismos e, no maximo, um decimal da regiao) ou e um texto colado que o leitor nao
 * entende, guardado como veio para o campo ficar em erro. O milhar so existe na tela (`MilharNaTela`).
 *
 * - Digitando (um caractere por vez): o ponto ou a virgula tocados viram o decimal da regiao na hora (o teclado que so tem
 *   "." no Brasil escreve ","); um segundo decimal e ignorado; o que nao e algarismo nao entra.
 * - Colando (ou trocando varios caracteres de uma vez): o texto vai ao leitor. Se ele entende ("1.000" no Brasil e mil,
 *   "1.000,50", "0,05"), fica o valor limpo, e a tela mostra com o milhar. Se nao entende ("1.5" no Brasil), fica como veio
 *   e o campo fica em erro: nada e adivinhado. Uma excecao, onde nao ha o que adivinhar: o outro sinal depois de nada ou
 *   so de zeros ("0.05", ".5", "0.0000000002") so pode ser decimal, e vira o da regiao.
 */
internal object EntradaDeNumero {
    private const val maximo = 40
    /** As casas com que o leitor e consultado so para saber se o texto e um numero. */
    private const val casasDaSonda = 60

    private fun algarismo(c: Char): Boolean = c in '0'..'9'

    fun limpo(cru: String): Boolean {
        val partes = cru.split(Formato.decimal)
        return partes.size <= 2 && partes.all { parte -> parte.all(::algarismo) }
    }

    /** O texto guardado depois de uma edicao: `cru` e o que o campo tinha, `novo` o que passou a ter. */
    fun editado(novo: String, cru: String): String {
        if (limpo(cru)) {
            umaEdicao(novo, cru)?.let { (antes, inserido, depois) ->
                if (inserido == '.' || inserido == ',') {
                    // O separador tocado e o decimal da regiao. Ja havendo um, a tecla nao faz nada.
                    if (cru.contains(Formato.decimal)) return cru
                    return (antes.filter(::algarismo) + Formato.decimal + depois.filter(::algarismo)).take(maximo)
                }
                val decimal = Formato.decimal[0]
                return novo.filter { algarismo(it) || it == decimal }.take(maximo)
            }
        }
        // Colado: o leitor decide.
        var candidato = novo.filterNot { it == ' ' || it == '\u00A0' || it == '\u202F' || it == '\u2009' || it == '\n' || it == '\t' }.take(maximo)
        if (candidato.isEmpty()) return candidato
        if (Formato.lerQuantidade(candidato, casasDaSonda) == null) {
            // O leitor recusou. O unico caso em que o outro sinal so pode ser decimal: um so, sem o decimal da regiao, e
            // antes dele nada ou so zeros ("0.05", ".5", "0.0000000002" e "00.1" no Brasil; ",5" e "0,05" em ingles).
            // Milhar nunca comeca com zero. E o preco copiado de um site: antes ficava o campo em erro e o botao morto.
            val trocado = decimalDepoisDeZeros(candidato) ?: return candidato
            if (Formato.lerQuantidade(trocado, casasDaSonda) == null) return candidato
            candidato = trocado
        }
        return if (limpo(candidato)) candidato else candidato.replace(Formato.milhar, "")
    }

    /**
     * `texto` com o outro sinal ("." onde o decimal e ",", "," onde e ".") trocado pelo decimal da regiao, so quando ele
     * nao pode ser milhar: aparece uma vez, nao ha decimal da regiao, e a parte antes dele e vazia ou so zeros. "1.5" e
     * "1.000" nao entram (ambiguos: "1.000" e mil no Brasil, e "1.5" continua recusado). O mesmo do nucleo
     * (`TradeAmountInput.leadingZeroDecimal`).
     */
    internal fun decimalDepoisDeZeros(texto: String): String? {
        val outro = when (Formato.decimal) {
            "," -> '.'
            "." -> ','
            else -> return null
        }
        if (texto.contains(Formato.decimal) || texto.count { it == outro } != 1) return null
        val onde = texto.indexOf(outro)
        if (!texto.substring(0, onde).all { it == '0' }) return null
        return texto.substring(0, onde) + Formato.decimal + texto.substring(onde + 1)
    }

    /**
     * A linha de erro embaixo de um campo de numero cujo texto o leitor nao le com as casas do campo; `null` com o campo
     * vazio ou lido. Os mesmos textos do iOS (`TradeAmountInput.fieldNote`): o separador da regiao quando o texto nem e
     * numero para o leitor, e as casas do campo quando sobram.
     */
    fun nota(texto: String, casas: Int): String? {
        if (texto.isEmpty() || Formato.lerQuantidade(texto, casas) != null) return null
        if (Formato.lerQuantidade(texto, maxOf(casas, casasDaSonda)) != null) return t("Casas decimais demais. Este campo aceita até %lld.", casas)
        return when (Formato.decimal) {
            "," -> t("Não entendi este número. Use vírgula nas casas decimais.")
            "." -> t("Não entendi este número. Use ponto nas casas decimais.")
            else -> t("Não entendi este número.")
        }
    }

    /** `novo` difere de `antigo` por um caractere inserido, apagado ou trocado: o antes, o inserido (se houve) e o depois. */
    private fun umaEdicao(novo: String, antigo: String): Triple<String, Char?, String>? {
        if (novo == antigo) return null
        var inicio = 0
        while (inicio < minOf(novo.length, antigo.length) && novo[inicio] == antigo[inicio]) inicio++
        var fimNovo = novo.length
        var fimAntigo = antigo.length
        while (fimNovo > inicio && fimAntigo > inicio && novo[fimNovo - 1] == antigo[fimAntigo - 1]) {
            fimNovo--
            fimAntigo--
        }
        if (fimNovo - inicio > 1 || fimAntigo - inicio > 1) return null
        return Triple(novo.substring(0, inicio), if (fimNovo - inicio == 1) novo[inicio] else null, novo.substring(fimNovo))
    }
}

/**
 * O separador de milhar da regiao no campo, so na tela (como o campo do envio): "10000000" aparece "10.000.000" (e
 * "10,000,000" em ingles; na India, "1,00,00,000", com os grupos do ICU, `Formato.separaDepois`). O texto guardado e o que se digitou; o mapa de posicoes leva o cursor para o lugar certo dos
 * dois lados. O texto que nao e limpo (o colado que o leitor nao entende, o calculado que ja vem agrupado) aparece como esta.
 */
internal object MilharNaTela : VisualTransformation {
    fun agrupado(cru: String): String = filter(AnnotatedString(cru)).text.text

    override fun filter(text: AnnotatedString): TransformedText {
        val cru = text.text
        if (!EntradaDeNumero.limpo(cru)) return TransformedText(text, OffsetMapping.Identity)
        val fim = cru.indexOf(Formato.decimal).let { if (it < 0) cru.length else it }
        val inteiro = cru.substring(0, fim)
        if (inteiro.length <= Formato.grupoPrimario) return TransformedText(text, OffsetMapping.Identity)
        val grupo = Formato.milhar
        // Onde cada posicao do texto digitado cai no texto mostrado.
        val ida = IntArray(cru.length + 1)
        val saida = StringBuilder()
        for (i in cru.indices) {
            ida[i] = saida.length
            saida.append(cru[i])
            val restam = inteiro.length - 1 - i
            if (i < inteiro.length - 1 && Formato.separaDepois(restam)) saida.append(grupo)
        }
        ida[cru.length] = saida.length
        val mostrado = saida.toString()
        return TransformedText(AnnotatedString(mostrado), object : OffsetMapping {
            override fun originalToTransformed(offset: Int): Int = ida[offset.coerceIn(0, cru.length)]
            override fun transformedToOriginal(offset: Int): Int {
                val alvo = offset.coerceIn(0, mostrado.length)
                var original = 0
                while (original < cru.length && ida[original + 1] <= alvo) original++
                return original
            }
        })
    }
}

/**
 * O campo de um numero (`EntradaDeNumero`): o separador tocado vira o decimal da regiao, o milhar aparece enquanto se
 * digita, e o colado vai ao leitor. O texto que vem de fora (a fracao do saldo, o preco de agora, outra rede) entra com o
 * cursor no fim. `casas`: as do numero deste campo; com texto que o leitor nao entende, o campo fica em erro.
 */
@Composable
internal fun CampoDeNumero(texto: String, estilo: TextStyle, modifier: Modifier, casas: Int? = null, aoDigitar: (String) -> Unit) {
    var campo by remember { mutableStateOf(TextFieldValue(texto, TextRange(texto.length))) }
    LaunchedEffect(texto) { if (campo.text != texto) campo = TextFieldValue(texto, TextRange(texto.length)) }
    val ilegivel = casas != null && campo.text.isNotEmpty() && Formato.lerQuantidade(campo.text, casas) == null
    BasicTextField(
        campo, { novo ->
            // So o cursor ou a selecao mudou.
            if (novo.text == campo.text) {
                campo = novo
                return@BasicTextField
            }
            val guardado = EntradaDeNumero.editado(novo.text, campo.text)
            campo = when {
                guardado == novo.text -> novo
                // O separador trocado pelo decimal da regiao: o cursor fica onde estava.
                guardado.length == novo.text.length -> TextFieldValue(guardado, novo.selection)
                else -> TextFieldValue(guardado, TextRange(guardado.length))
            }
            if (guardado != texto) aoDigitar(guardado)
        },
        singleLine = true, textStyle = if (ilegivel && estilo.color != Color.Transparent) estilo.copy(color = Paleta.baixa) else estilo,
        cursorBrush = SolidColor(Paleta.acento), visualTransformation = MilharNaTela,
        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Decimal, autoCorrectEnabled = false), modifier = modifier,
    )
}

@Composable
private fun PilulaDoToken(ativo: AtivoDaTroca?, acao: () -> Unit) {
    Row(
        // Como no iOS: cantos do cartao (nao capsula), fundo da trilha, logo de 24.
        Modifier.height(40.dp).clip(RoundedCornerShape(Raio.cartao)).background(Paleta.trilho).clickable(onClick = acao).padding(horizontal = Espaco.sm),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        if (ativo != null) {
            LogoDaMoeda(ativo.coingecko, ativo.simbolo, 24.dp, rede = ativo.rede, redeCoingecko = ativo.redeCoingecko, anel = Paleta.trilho,
                        naoConferido = !ativo.conferido)
            Text(ativo.simbolo, style = estilo(Tipo.acao), color = Paleta.tinta, maxLines = 1)
        } else {
            Text(t("Escolher token"), style = estilo(Tipo.acao), color = Paleta.tinta)
        }
        Icone(Icones.abaixo, Paleta.tintaApagada, tamanho = 12.dp)
    }
}

/** Ordem grande: de uma vez, pelo preco da ordem inteira, ou em partes, por um preco melhor. */
@Composable
internal fun EscolhaDeExecucao(partes: RetratoDaTroca.Partes, emPartes: Boolean, aoEscolher: (Boolean) -> Unit) {
    Column(Modifier.padding(top = Espaco.md), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        OpcaoDeExecucao(!emPartes, t("De uma vez"), null, partes.notaDeUmaVez, partes.deUmaVez) { aoEscolher(false) }
        OpcaoDeExecucao(emPartes, t("Em partes"), partes.ganho, t("Preço melhor, preenchida pela CoW conforme chega liquidez, em até 1 hora"), partes.emPartes) {
            aoEscolher(true)
        }
    }
}

@Composable
private fun OpcaoDeExecucao(escolhida: Boolean, titulo: String, ganho: String?, nota: String, quantia: String, acao: () -> Unit) {
    val forma = RoundedCornerShape(Raio.cartao)
    val toque = toqueDeSelecao()
    Row(
        Modifier.fillMaxWidth().clip(forma).background(Paleta.corpo).border(1.dp, if (escolhida) Paleta.bordaForte else Paleta.borda, forma)
            .clickable {
                if (!escolhida) toque()
                acao()
            }.padding(Espaco.md),
        horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
    ) {
        Box(Modifier.size(20.dp).clip(CircleShape).border(1.5.dp, if (escolhida) Paleta.tinta else Paleta.tintaMorta, CircleShape),
            contentAlignment = Alignment.Center) {
            if (escolhida) Box(Modifier.size(10.dp).clip(CircleShape).background(Paleta.tinta))
        }
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                Text(titulo, style = estilo(Tipo.linha), color = Paleta.tinta)
                if (ganho != null) Text(ganho, style = estilo(Tipo.nota), fontWeight = FontWeight.SemiBold, color = Paleta.alta)
                Spacer(Modifier.weight(1f))
                Text(quantia, style = estilo(Tipo.linha), color = if (escolhida) Paleta.tinta else Paleta.tintaSuave, maxLines = 1)
            }
            Text(nota, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
        }
    }
}

// MARK: Tolerancia

private val marcas = listOf(10, 50, 100, 300, 1_000)

/** As marcas a distancias iguais, a escala linear entre duas vizinhas: o trecho baixo ganha espaco. */
private fun posicao(bps: Int): Float {
    val valor = bps.coerceIn(10, 1_000).toDouble()
    for (i in 0 until marcas.lastIndex) {
        if (valor <= marcas[i + 1]) return ((i + (valor - marcas[i]) / (marcas[i + 1] - marcas[i])) / marcas.lastIndex).toFloat()
    }
    return 1f
}

private fun valorEm(razao: Float): Int {
    val x = razao.coerceIn(0f, 1f) * marcas.lastIndex
    val i = minOf(x.toInt(), marcas.lastIndex - 1)
    val cru = marcas[i] + (x - i) * (marcas[i + 1] - marcas[i])
    return (Math.round(cru / 10.0) * 10).toInt().coerceIn(10, 1_000)
}

private fun rotulo(bps: Int) = Formato.agrupado(bps / 100.0, 2, aparar = true) + "%"

/**
 * T4: a tolerancia de preco. A ponta esquerda e "Auto": a menor que costuma passar para o par,
 * recalculada a cada cotacao. `aoMudar(null)` volta ao automatico. O preenchimento fica sempre na
 * tinta do app, monocromatico como o resto (pedido do dono, 23/10/2026: o mesmo controle, "so tirando
 * as cores"; antes ele ia do branco ao amarelo e ao rosa).
 */
@Composable
internal fun Tolerancia(bps: Int, automatica: Boolean, auto: Int, modifier: Modifier = Modifier, aoMudar: (Int?) -> Unit) {
    var arrasto by remember { mutableStateOf<Float?>(null) }
    val toque = toqueDeSelecao()
    val alvo = if (automatica) 0f else posicao(bps)
    val mostrada by animateFloatAsState(arrasto ?: alvo, tween(if (arrasto != null) 0 else 180), label = "tolerancia")
    fun escolher(razao: Float) {
        val valor = valorEm(razao)
        val novoAuto = valor <= 10
        if (novoAuto == automatica && (novoAuto || valor == bps)) return
        toque()
        aoMudar(if (novoAuto) null else valor)
    }
    val texto = if (automatica) t("Auto · %@", rotulo(auto)) else rotulo(bps)
    val explicacao = when {
        automatica -> t("A menor que costuma passar para este par, recalculada a cada cotação.")
        bps < 30 -> t("Protege mais o preço, mas a troca pode falhar se o mercado se mexer, e a taxa da rede é cobrada mesmo assim.")
        bps < 101 -> t("Equilíbrio: passa na maioria das trocas sem deixar espaço grande para robôs.")
        bps < 301 -> t("Passa mesmo com o mercado agitado ou com pouca liquidez. Em troca, você aceita receber até %@ a menos, e robôs podem explorar essa diferença.", texto)
        else -> t("Só para token com taxa na transferência ou liquidez muito baixa. Você aceita receber até %@ a menos, e robôs podem explorar essa diferença.", texto)
    }
    Column(modifier, verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(t("Tolerância de preço"), style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.weight(1f))
            Text(texto, style = estilo(Tipo.linha), color = Paleta.tinta)
        }
        // O gesto vive enquanto a regua existe e chama sempre a escolha de agora: com a tolerancia como
        // chave, cada valor novo reiniciava o gesto no meio do arrasto, e a bolinha ficava presa.
        val escolhaDeAgora by rememberUpdatedState<(Float) -> Unit> { escolher(it) }
        BoxWithConstraints(
            Modifier.fillMaxWidth().height(34.dp)
                .pointerInput(Unit) { detectTapGestures { escolhaDeAgora(it.x / size.width) } }
                .pointerInput(Unit) {
                    detectHorizontalDragGestures(
                        onDragStart = { inicio -> arrasto = (inicio.x / size.width).coerceIn(0f, 1f) },
                        onDragEnd = { arrasto = null }, onDragCancel = { arrasto = null },
                    ) { mudanca, _ ->
                        val razao = (mudanca.position.x / size.width).coerceIn(0f, 1f)
                        arrasto = razao
                        escolhaDeAgora(razao)
                    }
                },
            contentAlignment = Alignment.CenterStart,
        ) {
            val largura = maxWidth
            val bolinha = if (arrasto != null) 30.dp else 24.dp
            Box(Modifier.fillMaxWidth().height(6.dp).clip(CircleShape).background(Paleta.trilho))
            Box(Modifier.width(maxOf(6.dp, largura * mostrada)).height(6.dp).clip(CircleShape).background(Paleta.tinta))
            for (marca in marcas) {
                Box(Modifier.offset(x = largura * posicao(marca) - 2.dp).size(4.dp).clip(CircleShape)
                        .background(if (!automatica && marca <= bps) Paleta.vazio.copy(alpha = 0.35f) else Paleta.bordaForte))
            }
            Box(Modifier.offset(x = ((largura * mostrada) - bolinha / 2).coerceIn(0.dp, largura - bolinha)).size(bolinha).clip(CircleShape).background(Paleta.tinta))
        }
        BoxWithConstraints(Modifier.fillMaxWidth().height(24.dp)) {
            val largura = maxWidth
            marcas.forEachIndexed { indice, marca ->
                val escolhida = if (automatica) indice == 0 else marca == bps
                val nome = if (indice == 0) t("Auto") else rotulo(marca)
                val posicionado = when (indice) {
                    0 -> Modifier.align(Alignment.TopStart)
                    marcas.lastIndex -> Modifier.align(Alignment.TopEnd)
                    else -> Modifier.offset(x = largura * posicao(marca) - 20.dp).width(40.dp)
                }
                Text(
                    nome, style = estilo(Tipo.nota), color = if (escolhida) Paleta.tinta else Paleta.tintaApagada, textAlign = TextAlign.Center, maxLines = 1,
                    modifier = posicionado.clickable {
                        toque()
                        aoMudar(if (indice == 0) null else marca)
                    }.padding(vertical = 4.dp),
                )
            }
        }
        // A explicacao em cinza, sem cor de alerta: o texto ja diz o que se troca.
        Text(explicacao, style = estilo(Tipo.nota), color = Paleta.tintaApagada)
    }
}

// MARK: A cotacao

@Composable
internal fun LinhasDaCotacao(controle: ControleDaTroca, r: RetratoDaTroca, cotacao: RetratoDaTroca.Cotacao, mudar: (JSONObject) -> Unit, aoVerRota: () -> Unit) {
    var invertida by remember { mutableStateOf(false) }
    var detalhes by remember { mutableStateOf(false) }
    // A cotacao de um pedido que ja mudou fica apagada ate a nova chegar.
    val apagada by animateFloatAsState(if (cotacao.atual) 1f else 0.45f, tween(180), label = "cotacao")
    Column(Modifier.padding(top = Espaco.lg).fillMaxWidth().animateContentSize().graphicsLayer { alpha = apagada },
           verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(
                if (invertida) cotacao.precoInvertido else cotacao.preco, style = estilo(Tipo.nota), color = Paleta.tinta, maxLines = 1,
                overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f).clickable { invertida = !invertida },
            )
            RelogioDaCotacao(controle.proxima, controle.buscando)
        }
        Row(Modifier.fillMaxWidth().clickable(onClick = aoVerRota).padding(vertical = 2.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Row(horizontalArrangement = Arrangement.spacedBy((-6).dp)) {
                for (provedor in cotacao.provedores) LogoDoProvedor(provedor, 20.dp, Modifier.border(2.dp, Paleta.vazio, CircleShape))
            }
            Text(cotacao.rota, style = estilo(Tipo.nota), color = Paleta.tintaSuave, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
            Text(t("Ver rota"), style = estilo(Tipo.nota), fontWeight = FontWeight.SemiBold, color = Paleta.tinta)
        }
        val taxa = cotacao.taxaDaRede
        if (taxa != null) {
            // A bomba de combustivel e a taxa da rede na moeda do dono, como no iOS.
            val valor = Formato.valor(taxa, r.moeda)
            val descricao = t("Taxa da rede %@, sem taxa da Escalibur", valor)
            Row(Modifier.clearAndSetSemantics { contentDescription = descricao }, verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                Icone(Icones.bomba, Paleta.tintaSuave, tamanho = 14.dp)
                // Estimada pelo provedor da troca, e nao a do plano: por isso o "≈", como no iOS.
                Text(t("%@ · sem taxa da Escalibur", "≈ $valor"), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
            }
        } else {
            Text(t("Sem taxa da Escalibur. A taxa da rede aparece na revisão."), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
        }
        r.abaixoDoAlvo?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.cautela) }
        // A taxa que o proprio token cobra, numa linha so dela (nunca na tolerancia), como no iOS. Acima de 10%, o aviso e a caixa.
        cotacao.taxaDoToken?.let { taxa ->
            // M1 do fecho de 08/12/2026: a perda que so a simulacao da troca mostrou nao e dita como taxa do token, e pede o
            // aceite em qualquer valor, como no iOS.
            val simulada = cotacao.naSimulacao
            if (simulada != null) Text(simulada, style = estilo(Tipo.nota), color = Paleta.cautela)
            else Text(t("Taxa do token: %@", taxa), style = estilo(Tipo.nota), color = if (cotacao.taxaPedeAceite) Paleta.cautela else Paleta.tintaSuave)
            if (cotacao.taxaPedeAceite) {
                Text(if (simulada != null) t("A estimativa e o mínimo já descontam essa diferença.")
                     else t("O que chega à sua carteira já vem sem a taxa. Para vender depois, ela é cobrada de novo."), style = estilo(Tipo.nota),
                     color = Paleta.cautela)
                Aceite(r.taxaDoTokenAceita, t("Entendo e quero trocar assim"), solto = true, habilitado = cotacao.atual) {
                    mudar(JSONObject().put("aceitarTaxaDoToken", it).put("taxaVista", cotacao.taxaBps.toString()))
                }
            }
        }
        // Os poderes que o dono do contrato do token comprado ainda tem (token da lista): uma frase fixa por poder, no maximo
        // duas, como no iOS. "Verificado" nao quer dizer "sem risco" (pedido do dono, 08/12/2026).
        cotacao.poderes.forEach { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave) }
        // Em cinza, o texto secundario de sempre, sem cor de alerta (pedido do dono, 23/10/2026).
        r.naoVerificado?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave) }
        val impacto = cotacao.impacto ?: 0.0
        when (cotacao.nivel) {
            "visivel" -> Text(t("Impacto no preço %@%%", Formato.agrupado(impacto, 2)), style = estilo(Tipo.nota), color = Paleta.baixa)
            "confirmar" -> {
                Text(t("Esta ordem move o preço em %@%%. Dividir em ordens menores ajuda.", Formato.agrupado(impacto, 1)), style = estilo(Tipo.nota), color = Paleta.baixa)
                // O aceite leva o impacto desenhado, e so na cotacao do pedido de agora: o nucleo grava se for o mesmo.
                Aceite(r.impactoAceito, t("Entendo e quero trocar assim"), solto = true, habilitado = cotacao.atual) {
                    mudar(JSONObject().put("aceitarImpacto", it).put("impactoVisto", cotacao.impacto?.toString() ?: ""))
                }
            }
            // A partir de 15% (decisao do dono em 09/12/2026): o aviso vermelho com a porcentagem e a perda, e o mesmo aceite da
            // confirmacao, como no iOS. Antes a troca era recusada aqui ("Impacto no preço alto demais").
            "severo" -> {
                val percentual = cotacao.impactoPercentual ?: (Formato.agrupado(impacto, 1) + "%")
                val perda = cotacao.impactoPerda?.let { Formato.valor(it, r.moeda) } ?: cotacao.impactoPerdaNoToken
                val aviso = if (perda != null) t("Esta troca perde %@ para o impacto no preço. Você recebe cerca de %@ a menos.", percentual, perda)
                            else t("Esta troca perde %@ para o impacto no preço.", percentual)
                Text(aviso, style = estilo(Tipo.nota), color = Paleta.baixa)
                Aceite(r.impactoAceito, t("Entendo e quero trocar assim"), solto = true, habilitado = cotacao.atual) {
                    mudar(JSONObject().put("aceitarImpacto", it).put("impactoVisto", cotacao.impacto?.toString() ?: ""))
                }
            }
        }
        // Sem preco de referencia, com uma fonte ou com duas (checagem final de 16/11/2026, M3): o aviso e a caixa do
        // aceite, como no iOS (pedido do dono, 05/11/2026). O aceite leva o minimo desenhado, e na cotacao de um pedido que ja mudou a caixa nao muda.
        if (cotacao.semComparacao) {
            Text(t("Não há preço de referência do mercado para comparar com esta cotação. Um preço manipulado não seria percebido pela carteira."),
                 style = estilo(Tipo.nota), color = Paleta.cautela)
            Aceite(r.semComparacaoAceita, t("Entendo que agora não há preço de referência do mercado e que o preço pode estar manipulado."),
                   habilitado = cotacao.atual) {
                mudar(JSONObject().put("aceitarSemComparacao", it).put("garantidoVisto", cotacao.garantido).put("entradaVista", cotacao.entrada))
            }
            // O botao apaga sozinho quando o aceite cai: o TalkBack ouve por que, como o VoiceOver no iOS.
            val mudou = t("A cotação mudou. Confira e marque de novo.")
            val vista = LocalView.current
            @Suppress("DEPRECATION")
            LaunchedEffect(r.semComparacaoCaiu) { if (r.semComparacaoCaiu) vista.announceForAccessibility(mudou) }
            if (r.semComparacaoCaiu) Text(mudou, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
        }
        // Mais de 5% abaixo do preco de mercado (decisao do dono em 08/12/2026): o aviso com a porcentagem e a caixa do aceite,
        // sem recusa por preco, como no iOS. Acima de 15%, em vermelho (a cor de queda) e com a perda na moeda do dono.
        cotacao.abaixoDoMercado?.let { percentual ->
            val perda = cotacao.abaixoPerda?.let { Formato.valor(it, r.moeda) } ?: cotacao.abaixoPerdaNoToken
            val aviso = if (cotacao.abaixoDoMercadoVermelho && perda != null)
                t("Esta cotação está %@ abaixo do preço de mercado. Você recebe cerca de %@ a menos.", percentual, perda)
            else t("Esta cotação está %@ abaixo do preço de mercado.", percentual)
            Text(aviso, style = estilo(Tipo.nota), color = if (cotacao.abaixoDoMercadoVermelho) Paleta.baixa else Paleta.cautela)
            Aceite(r.abaixoDoMercadoAceito, t("Entendo que vou receber menos que o preço de mercado."), habilitado = cotacao.atual) {
                mudar(JSONObject().put("aceitarAbaixoDoMercado", it).put("garantidoVisto", cotacao.garantido).put("entradaVista", cotacao.entrada)
                    .put("desvioVisto", cotacao.desvio ?: ""))
            }
            val mudou = t("A cotação mudou. Confira e marque de novo.")
            val vista = LocalView.current
            @Suppress("DEPRECATION")
            LaunchedEffect(r.abaixoDoMercadoCaiu) { if (r.abaixoDoMercadoCaiu) vista.announceForAccessibility(mudou) }
            if (r.abaixoDoMercadoCaiu) Text(mudou, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
        }
        Row(Modifier.clickable { detalhes = !detalhes }.padding(vertical = 4.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(t("Detalhes"), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
            Icone(if (detalhes) Icones.acima else Icones.abaixo, Paleta.tintaApagada, tamanho = 11.dp)
        }
        if (detalhes) {
            Detalhe(t("Garantido"), cotacao.garantidoTexto)
            Detalhe(t("Cotação do provedor"), cotacao.doProvedor)
            cotacao.prazo?.let { Detalhe(t("Prazo da ordem"), it) }
            cotacao.impacto?.let { Detalhe(t("Impacto no preço"), Formato.agrupado(it, 2) + "%") }
            if (r.protecao) Detalhe(t("Proteção contra robôs"), t("ligada"))
        }
    }
}

@Composable
internal fun Detalhe(rotulo: String, valor: String) {
    Row(Modifier.heightIn(min = 24.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(rotulo, style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.weight(1f))
        Text(valor, style = estilo(Tipo.nota), color = Paleta.tinta, textAlign = TextAlign.End)
    }
}

/**
 * A proxima cotacao: um anel amarelo que esvazia, com os segundos no meio. Cada segundo mostrado
 * esvazia ate o seguinte, e o ultimo chega a zero bem quando a busca comeca. Buscando, o anel fica
 * vazio, com o trilho respirando, e a cotacao nova o enche de volta (pedido do dono, 23/10/2026: no
 * fim ele voltava um quarto de volta e ficava girando).
 */
@Composable
private fun RelogioDaCotacao(segundos: Int, buscando: Boolean) {
    val parado = movimentoReduzido()
    val mostrado = if (buscando) 0 else segundos.coerceIn(0, 15)
    val restante = (mostrado - 1).coerceAtLeast(0) / 15f
    // Recomecou (cotacao nova): enche rapido; contando: esvazia no ritmo do segundo.
    val enchendo = !buscando && segundos >= 15
    val fracao by animateFloatAsState(
        restante, if (parado) tween(0) else if (enchendo) tween(450, easing = FastOutSlowInEasing) else tween(1000, easing = LinearEasing), label = "relogio",
    )
    val respiro = rememberInfiniteTransition(label = "buscando").animateFloat(
        0.22f, 0.52f, infiniteRepeatable(tween(600, easing = FastOutSlowInEasing), RepeatMode.Reverse), label = "respiro",
    )
    Box(Modifier.size(24.dp), contentAlignment = Alignment.Center) {
        Canvas(Modifier.size(24.dp)) {
            val traco = 2.5.dp.toPx()
            val trilho = if (buscando && !parado) respiro.value else 0.22f
            drawCircle(Paleta.cautela.copy(alpha = trilho), style = Stroke(traco), radius = size.minDimension / 2 - traco / 2)
            if (fracao > 0.001f) {
                drawArc(Paleta.cautela, -90f, 360f * fracao, false, topLeft = Offset(traco / 2, traco / 2),
                        size = Size(size.width - traco, size.height - traco), style = Stroke(traco, cap = StrokeCap.Round))
            }
        }
        Text("$mostrado", color = Paleta.cautela, fontSize = 10.sp, fontWeight = FontWeight.SemiBold)
    }
}

/**
 * O logo de quem executa a troca ou a ponte, das imagens do app (as mesmas do iOS): os de quem tem
 * token vem do CoinGecko (UNI, SHIB, ACX, USDT0); os de LI.FI, De¹ e Circle, do site de cada um
 * (pedido do dono, 23/10/2026); o da 1inch, da lista de logos da Trust Wallet, remontado pelo sips no sandbox
 * e conferido a mao (07/12/2026). Nome desconhecido: a inicial num disco.
 */
@Composable
fun LogoDoProvedor(nome: String, tamanho: Dp, modifier: Modifier = Modifier) {
    val contexto = LocalContext.current
    val chave = nome.lowercase()
    val arquivo = listOf("1inch" to "provedor-1inch", "velora" to "provedor-velora", "kyber" to "provedor-kyberswap", "cow" to "provedor-cow", "jupiter" to "provedor-jupiter",
                         "pancake" to "provedor-pancakeswap", "uniswap" to "provedor-uniswap", "shiba" to "provedor-shibaswap",
                         "li.fi" to "provedor-lifi", "lifi" to "provedor-lifi", "de¹" to "provedor-de1", "de1" to "provedor-de1",
                         "across" to "provedor-across", "circle" to "provedor-circle", "cctp" to "provedor-circle", "usdt0" to "provedor-usdt0",
                         "stellar" to "rede-stellar", "xrp" to "rede-xrpl").firstOrNull { chave.contains(it.first) }?.second
    val imagem = remember(arquivo) { arquivo?.let { Logos.imagem(contexto, it) } }
    // O coelho da PancakeSwap vem sem fundo: o disco azul da marca por tras.
    val coelho = arquivo == "provedor-pancakeswap"
    Box(modifier.size(tamanho).clip(CircleShape).background(if (coelho) Color(0xFF1FC7D4) else Paleta.controle), contentAlignment = Alignment.Center) {
        if (imagem != null) {
            Image(imagem, null, Modifier.size(if (coelho) tamanho * 0.68f else tamanho), contentScale = if (coelho) ContentScale.Fit else ContentScale.Crop,
                  filterQuality = FilterQuality.High)
        } else {
            Text(nome.take(1).uppercase(), color = Paleta.tinta, fontWeight = FontWeight.Bold, fontSize = (tamanho.value * 0.5f).sp)
        }
    }
}

/** As logos redondas de onde a ordem limite fica (pedido do dono, 07/12/2026): a da 1inch, a da CoW, ou as duas sobrepostas em "Nas duas". */
@Composable
fun LogosDoLivro(livro: String, tamanho: Dp = 16.dp) {
    Row(horizontalArrangement = Arrangement.spacedBy(-tamanho * 0.3f), modifier = Modifier.clearAndSetSemantics {}) {
        if (livro != "cow") LogoDoProvedor("1inch", tamanho)
        if (livro != "oneInch") LogoDoProvedor("CoW", tamanho)
    }
}

// MARK: As folhas

/**
 * A folha das telas da troca, na altura media. `ajustada`: na altura do conteudo, que a propria folha rola (o
 * `FittedScrollSheet` do iOS): a altura pedida e a da folha menos a janela do meio mais o meio inteiro, e o meio aparece todo,
 * sem rolar; passando da tela, a folha para no alto e o meio rola por dentro.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun Folha(titulo: String, aoFechar: () -> Unit, ajustada: Boolean = false, conteudo: @Composable (fechar: (() -> Unit) -> Unit) -> Unit) {
    val controleDaFolha = remember { ControleDaFolha() }
    fun fechar(depois: () -> Unit) {
        controleDaFolha.depois = depois
        controleDaFolha.fechar()
    }
    FolhaDoIos(aoFechar = { aoFechar(); controleDaFolha.depois?.invoke(); controleDaFolha.depois = null }, media = true, ajustada = ajustada) { fecharFolha ->
        controleDaFolha.fechar = fecharFolha
        if (ajustada) {
            val pedir = LocalAlturaDaFolha.current
            var folha by remember { mutableIntStateOf(0) }
            var janela by remember { mutableIntStateOf(0) }
            var meio by remember { mutableIntStateOf(0) }
            LaunchedEffect(folha, janela, meio) { if (folha > 0 && meio > 0) pedir?.invoke((folha - janela + meio).toFloat()) }
            Column(Modifier.fillMaxSize().onSizeChanged { folha = it.height }.background(Paleta.corpo).navigationBarsPadding()) {
                CabecalhoDaFolha(titulo, { fechar {} })
                Box(Modifier.weight(1f).fillMaxWidth().padding(top = Espaco.xs).onSizeChanged { janela = it.height }.verticalScroll(rememberScrollState())) {
                    Box(Modifier.onSizeChanged { meio = it.height }) { conteudo(::fechar) }
                }
            }
        } else {
            Column(Modifier.fillMaxSize().background(Paleta.corpo).navigationBarsPadding()) {
                CabecalhoDaFolha(titulo, { fechar {} })
                Box(Modifier.padding(top = Espaco.xs)) { conteudo(::fechar) }
            }
        }
    }
}

/**
 * A escolha do token. Vendendo, so o que a carteira tem nesta rede; as verificadas primeiro. Com `aoComprarDaBusca`
 * (comprando, na troca de agora), qualquer moeda pela busca de Receber, que recebe a rede e o ativo escolhidos.
 */
@Composable
internal fun FolhaDeTokens(controle: ControleDaTroca, vende: Boolean, r: RetratoDaTroca, aoFechar: () -> Unit,
                           aoComprarDaBusca: ((String, String) -> Unit)? = null, aoEscolher: (String) -> Unit) {
    var opcoes by remember { mutableStateOf<List<OpcaoDeToken>?>(null) }
    var busca by remember { mutableStateOf("") }
    // Sobe a cada moeda adicionada pelo contrato: a lista le de novo e ja traz a nova.
    var adicionadas by remember { mutableIntStateOf(0) }
    LaunchedEffect(adicionadas) { opcoes = controle.opcoes(vende) }
    val catalogo = remember { BuscaDaTroca() }
    // A rede e o contrato da moeda achada nesta rede que o Adicionar moeda esta salvando: quando ela volta pronta, com o mesmo
    // contrato, segue para a troca (como em `RedesDaTroca`).
    var adicionandoAqui by remember { mutableStateOf<Pair<String, String>?>(null) }
    Folha(t("Escolher token"), aoFechar) { fechar ->
        CampoDeBusca(busca, if (aoComprarDaBusca != null) t("Buscar qualquer moeda") else t("Buscar por nome"), Modifier.padding(horizontal = Espaco.margem)) { busca = it }
        val termo = busca.trim()
        // O contrato colado (pedido do dono, 14/12/2026): so as linhas dele, pelas regras das secoes de sempre (o nucleo, como o
        // `keepsContract` do iOS), sem a busca por nome e sem a busca de fora. A lista e a custom e a que a carteira tem vao
        // direto; a da lista de dentro do app, a usada numa troca e a de buscar na rede passam antes pelo Adicionar moeda.
        val porContrato = lembrarBuscaPorContrato(termo, "troca", rede = r.rede?.id, redes = r.redes.map { it.id }, vende = vende,
                                                  excluir = if (vende) r.compra?.id else r.vende?.id, versao = adicionadas)
        val contrato = porContrato != null && porContrato.ehContrato(termo)
        val todas = opcoes ?: emptyList()
        val lista = todas.filter { termo.isEmpty() || it.ativo.simbolo.contains(termo, true) || it.ativo.nome.contains(termo, true) }
        val conferidas = lista.filter { !it.fora && !it.outraRede }
        val fora = lista.filter { it.fora && !it.outraRede }
        // As moedas que a carteira tem nas outras redes (pedido do dono, 02/11/2026): escolher muda a rede la em cima.
        val outras = lista.filter { it.outraRede }
        // Comprando na troca de agora: a busca de todas as moedas sai sozinha quando nada daqui combina, e com o toque quando
        // combina. O nome de uma moeda que a carteira ja tem nao sai do celular a cada letra (revisao de 06/11/2026).
        val buscandoFora = !contrato && aoComprarDaBusca != null && opcoes != null && termo.length >= 2 &&
            (lista.isEmpty() || catalogo.ampliada == termo.lowercase())
        AcompanharBusca(catalogo, termo, buscandoFora)
        // A mesma moeda nesta rede, pelas duas fontes: logo abaixo do que a carteira ja tem aqui, antes das outras redes. So
        // onde a troca compra token fora da lista (EVM), e so com a busca de fora (nada local, ou o toque em "Buscar").
        val redeDaVenda = r.rede?.takeIf { it.compraFora }?.id
        val chaveNaRede = AcompanharNaRede(catalogo, termo, redeDaVenda, r.vende?.id, buscandoFora, adicionadas)
        val idsAqui = (conferidas + fora).map { it.ativo.id }.toSet()
        val achadosAqui = catalogo.naRede?.takeIf { chaveNaRede.isNotEmpty() && it.first == chaveNaRede }?.second
            ?.filter { it.getJSONObject("ativo").getString("id") !in idsAqui } ?: emptyList()
        // A moeda que a carteira tem em outra rede, achada nesta sem rede nenhuma, pela lista de dentro do app (revisao de
        // privacidade de 10/12/2026, como no iOS). A conferencia nas duas fontes so sai no toque na linha.
        val chaveSugerida = AcompanharSugeridas(controle, catalogo, termo, outras.map { it.ativo.id },
                                                redeDaVenda?.takeIf { aoComprarDaBusca != null }, adicionadas)
        // A mesma moeda ja achada pela busca de fora nao se repete.
        val moedasAchadas = achadosAqui.mapNotNull { it.opcional("moeda") }.toSet()
        val sugeridasAqui = catalogo.sugeridas?.takeIf { chaveSugerida.isNotEmpty() && it.first == chaveSugerida }?.second
            ?.filter { it.getString("moeda") !in moedasAchadas } ?: emptyList()
        var conferindo by remember { mutableStateOf<String?>(null) }
        var notaDaSugerida by remember { mutableStateOf<Pair<String, String>?>(null) }
        val escopo = rememberCoroutineScope()
        var adicionandoContrato by remember { mutableStateOf<Pair<String, String>?>(null) }
        // Salva pelo Adicionar moeda, a custom com o mesmo contrato nesta rede volta na lista de opcoes, e segue para a troca.
        LaunchedEffect(opcoes) {
            val (rede, contratoSalvo) = adicionandoContrato ?: return@LaunchedEffect
            val salva = opcoes?.firstOrNull { it.ativo.rede == rede && it.ativo.id.equals("$rede:$contratoSalvo", ignoreCase = true) }
                ?: return@LaunchedEffect
            adicionandoContrato = null
            fechar { aoEscolher(salva.ativo.id) }
        }
        LaunchedEffect(catalogo.naRede) {
            val (rede, contrato) = adicionandoAqui ?: return@LaunchedEffect
            val pronta = catalogo.naRede?.second?.firstOrNull {
                val ativo = it.getJSONObject("ativo")
                it.getBoolean("pronta") && ativo.getString("rede") == rede && ativo.opcional("contrato")?.equals(contrato, ignoreCase = true) == true
            } ?: return@LaunchedEffect
            adicionandoAqui = null
            fechar { aoComprarDaBusca?.invoke(rede, pronta.getJSONObject("ativo").getString("id")) }
        }
        // A confirmada no toque, salva pelo Adicionar moeda: volta na lista de opcoes desta rede (como moeda custom), e segue.
        LaunchedEffect(opcoes) {
            val (rede, contrato) = adicionandoAqui ?: return@LaunchedEffect
            val salva = opcoes?.firstOrNull { it.ativo.rede == rede && it.ativo.id.equals("$rede:$contrato", ignoreCase = true) }
                ?: return@LaunchedEffect
            adicionandoAqui = null
            fechar { aoComprarDaBusca?.invoke(rede, salva.ativo.id) }
        }
        LazyColumn(Modifier.fillMaxWidth().heightIn(min = 320.dp).padding(top = Espaco.xs, bottom = Espaco.md)) {
            if (contrato) {
                linhasDoContrato(porContrato) { linha ->
                    val ativo = linha.ativo
                    val rede = r.rede
                    when {
                        ativo != null && (linha.tipo == "listed" || linha.tipo == "custom" || linha.tipo == "held") ->
                            fechar { aoEscolher(ativo.id) }
                        rede != null -> {
                            adicionandoContrato = rede.id to linha.contrato
                            Navegacao.folha {
                                app.escalibur.wallet.ui.carteira.AdicionarMoedaCustom(inicial = linha.contrato, rede = rede.id) { Navegacao.fechar(); adicionadas++ }
                            }
                        }
                    }
                }
                return@LazyColumn
            }
            if (opcoes == null) item {
                Box(Modifier.fillMaxWidth().padding(Espaco.lg), contentAlignment = Alignment.Center) { Girando(Paleta.tintaSuave, 20.dp) }
            }
            if ((fora.isNotEmpty() || achadosAqui.isNotEmpty() || sugeridasAqui.isNotEmpty() || outras.isNotEmpty()) && conferidas.isNotEmpty()) {
                item { Secao(t("Verificadas")) }
            }
            items(conferidas, key = { it.ativo.id }) { opcao -> LinhaDoToken(opcao) { fechar { aoEscolher(opcao.ativo.id) } } }
            if (fora.isNotEmpty() || achadosAqui.isNotEmpty() || sugeridasAqui.isNotEmpty()) {
                item { Secao(t("Fora da lista verificada")) }
                items(fora, key = { "fora-" + it.ativo.id }) { opcao -> LinhaDoToken(opcao) { fechar { aoEscolher(opcao.ativo.id) } } }
                // A pesquisada nesta rede, com a rede escrita na linha: a ja salva vai direto, a nova passa pelo Adicionar moeda
                // (nome, simbolo e casas lidos na rede); na revisao, o cartao do contrato.
                items(achadosAqui, key = { "aqui-" + it.getJSONObject("ativo").getString("id") }) { opcao ->
                    val ativo = AtivoRecebivel.de(opcao.getJSONObject("ativo"))
                    // A logo da moeda que as duas fontes confirmaram neste contrato (a SHIB na Binance-Peg da BNB Chain), pela
                    // regra do nucleo (`TokenLogoPolicy`, sem alto risco, suspeita nem imitacao), so a do pacote (14/12/2026), e so
                    // com o contrato na propria moeda ou numa ponte oficial dela pela lista embarcada (`CoinList.bridges`, 15/12/2026).
                    LinhaDaBuscaNaRede(ativo, logo = opcao.opcional("logoConfirmada")) {
                        if (opcao.getBoolean("pronta")) {
                            fechar { aoComprarDaBusca?.invoke(ativo.rede, ativo.id) }
                            return@LinhaDaBuscaNaRede
                        }
                        val contrato = ativo.contrato ?: return@LinhaDaBuscaNaRede
                        adicionandoAqui = ativo.rede to contrato
                        Navegacao.folha { app.escalibur.wallet.ui.carteira.AdicionarMoedaCustom(inicial = contrato, rede = ativo.rede) { Navegacao.fechar(); adicionadas++ } }
                    }
                }
                // A achada sem rede: nada entra antes da conferencia nas duas fontes, que so sai neste toque. Confirmada, segue
                // como a de cima (a salva vai direto; a nova passa pelo Adicionar moeda).
                items(sugeridasAqui, key = { "sugerida-" + it.getString("id") }) { sugerida ->
                    val id = sugerida.getString("id")
                    // So a moeda e a rede: o contrato, quando ha mais de um candidato, so sai da conferencia do toque.
                    val ativo = AtivoRecebivel(
                        id, sugerida.getString("rede"), sugerida.getString("redeNome"), sugerida.getString("redeCoingecko"), "evm",
                        sugerida.getString("simbolo"), sugerida.getString("nome"), null, false, null, false, false, "", false, null, null, null,
                    )
                    val nota = when {
                        conferindo == id -> t("Conferindo o contrato…")
                        notaDaSugerida?.first == id -> notaDaSugerida?.second
                        else -> null
                    }
                    // A logo: so a do pacote da moeda da lista de dentro do app (`moeda`), nunca baixada antes do toque; sem ela no
                    // pacote, as letras. Antes ficavam sempre as letras; o dono pediu a logo (14/12/2026). O nome e a logo vem da
                    // mesma lista confiavel que vai dentro do app, nada sai do celular por eles, e o selo de nao verificada continua.
                    // So a logo que o nucleo da (`logo`, `TradeCatalog.Suggestion.logoID`): desde 15/12/2026 (pedido do dono, a da
                    // SHIB na BNB Chain tinha voltado para as letras) a da moeda sugerida com qualquer numero de candidatos, porque a
                    // linha sugere a moeda e nenhum contrato foi escolhido ainda; o contrato so entra depois do toque, pelas duas
                    // fontes. Sem o campo (alto risco ou imitacao num candidato), as letras.
                    val logoDaSugerida = if (sugerida.isNull("logo")) null else sugerida.optString("logo").takeIf { it.isNotEmpty() }
                    LinhaDaBuscaNaRede(ativo, logo = logoDaSugerida, nota = nota, conferindo = conferindo == id) {
                        if (conferindo != null) return@LinhaDaBuscaNaRede
                        conferindo = id
                        notaDaSugerida = null
                        escopo.launch {
                            val resposta = controle.conferirNaRede(sugerida.getString("moeda"))
                            conferindo = null
                            val ok = resposta?.takeIf { it.optString("estado") == "ok" && it.has("ativo") }
                            val confirmado = ok?.let { AtivoRecebivel.de(it.getJSONObject("ativo")) }
                            when {
                                ok != null && confirmado != null && ok.getBoolean("pronta") ->
                                    fechar { aoComprarDaBusca?.invoke(confirmado.rede, confirmado.id) }
                                confirmado?.contrato != null -> {
                                    val contrato = confirmado.contrato ?: return@launch
                                    adicionandoAqui = confirmado.rede to contrato
                                    Navegacao.folha {
                                        app.escalibur.wallet.ui.carteira.AdicionarMoedaCustom(inicial = contrato, rede = confirmado.rede) { Navegacao.fechar(); adicionadas++ }
                                    }
                                }
                                resposta?.optString("estado") == "recusada" || confirmado != null -> notaDaSugerida = id to
                                    t("As fontes não confirmaram este contrato na %@. A moeda não foi adicionada.", r.rede?.nome ?: ativo.redeNome)
                                else -> notaDaSugerida = id to t("Não deu para conferir o contrato agora. Tente de novo.")
                            }
                        }
                    }
                }
            }
            if (outras.isNotEmpty()) {
                item { Secao(t("Suas moedas em outras redes")) }
                items(outras, key = { "outra-" + it.ativo.id }) { opcao -> LinhaDoToken(opcao, mostrarRede = true) { fechar { aoEscolher(opcao.ativo.id) } } }
            }
            // Qualquer moeda, como em Receber (pedido do dono, 06/11/2026): a rede dela e escolhida depois, e a moeda nova
            // passa antes pelo Adicionar moeda.
            if (aoComprarDaBusca != null && buscandoFora) {
                secaoDaBusca(catalogo, termo, lista.mapNotNull { it.ativo.coingecko }.toSet(), lista.isEmpty() && achadosAqui.isEmpty()) { achado ->
                    Navegacao.folha {
                        RedesDaTroca(achado, r.vende?.id) { rede, id ->
                            Navegacao.fechar()
                            fechar { aoComprarDaBusca(rede, id) }
                        }
                    }
                }
            } else if (aoComprarDaBusca != null && opcoes != null && termo.length >= 2) item {
                Row(
                    Modifier.fillMaxWidth().heightIn(min = Altura.linha).clickable { catalogo.ampliada = termo.lowercase() }.padding(horizontal = Espaco.margem),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
                ) {
                    Box(Modifier.size(36.dp).clip(CircleShape).background(Paleta.controle), contentAlignment = Alignment.Center) {
                        Icone(Icones.busca, Paleta.tinta, tamanho = 15.dp)
                    }
                    Text(t("Buscar “%@” em todas as moedas", termo), style = estilo(Tipo.linha), color = Paleta.tinta, maxLines = 2,
                         modifier = Modifier.weight(1f))
                }
            }
            if (vende && opcoes != null && lista.isEmpty()) item {
                val rede = r.rede?.nome ?: ""
                Text(if (termo.isEmpty()) t("Nada para vender na %@ ainda. Receba ou troque em outra rede primeiro.", rede)
                     else t("Nada com este nome entre o que você tem na %@.", rede),
                     style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.md))
            }
            // Qualquer token que os provedores trocam nesta rede, pelo contrato: lido na rede antes de entrar na lista.
            val rede = r.rede
            if (rede != null && rede.aceitaFora && (vende || rede.compraFora)) item {
                Row(
                    Modifier.fillMaxWidth().heightIn(min = Altura.linha).clickable {
                        Navegacao.folha { app.escalibur.wallet.ui.carteira.AdicionarMoedaCustom(rede = rede.id) { Navegacao.fechar(); adicionadas++ } }
                    }.padding(horizontal = Espaco.margem),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
                ) {
                    Box(Modifier.size(36.dp).clip(CircleShape).background(Paleta.controle), contentAlignment = Alignment.Center) {
                        Icone(Icones.mais, Paleta.tinta, tamanho = 15.dp)
                    }
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(t("Adicionar moeda pelo contrato"), style = estilo(Tipo.linha), color = Paleta.tinta)
                        Text(t("Qualquer token que os provedores trocam na %@", rede.nome), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                    }
                }
            }
        }
    }
}

@Composable
private fun Secao(titulo: String) {
    Text(titulo, style = estilo(Tipo.nota), color = Paleta.tintaSuave,
         modifier = Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.md, bottom = Espaco.xxs))
}

/** `mostrarRede`: o nome da rede na linha, inteiro, depois do nome da moeda ("Shiba Inu · Ethereum"), como no iOS. */
@Composable
private fun LinhaDoToken(opcao: OpcaoDeToken, mostrarRede: Boolean = false, acao: () -> Unit) {
    val ativo = opcao.ativo
    Row(
        Modifier.fillMaxWidth().heightIn(min = Altura.linha).clickable(onClick = acao).padding(horizontal = Espaco.margem),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
    ) {
        // O token fora da lista: a logo da moeda que o nucleo confirma pelo contrato (`logoConfirmada`, a mesma regra da Carteira
        // e do iOS, 14/12/2026); a de fora, so pelo nucleo, que confere a regra de novo (`saldos.logoDeFora`). Sem ela, as letras.
        LogoDaMoeda(opcao.logoConfirmada ?: ativo.coingecko, ativo.simbolo, 36.dp, rede = ativo.rede, redeCoingecko = ativo.redeCoingecko,
                    anel = Paleta.corpo, naoConferido = !ativo.conferido, logoConfirmada = opcao.logoConfirmada != null,
                    ativoDaLogo = opcao.logoConfirmada?.let { ativo.id })
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(ativo.simbolo, style = estilo(Tipo.linha), color = Paleta.tinta, maxLines = 1)
                if (!ativo.conferido) SeloDeToken(if (ativo.custom) TipoDeSelo.custom else TipoDeSelo.naoVerificado)
            }
            NomeComRede(ativo.nome, ativo.redeNome.takeIf { mostrarRede && it.isNotEmpty() })
        }
        opcao.quantidade?.let { Text(Formato.cripto(it, ativo.casas), style = estilo(Tipo.nota), color = Paleta.tinta) }
    }
}

/**
 * A moeda pesquisada achada na rede da venda ("receber.naRedeDaTroca", ou sem rede, "troca.sugeridasNaRede"): fora da lista,
 * com a rede escrita na linha. `nota`: uma frase embaixo do nome (a conferencia do toque); `conferindo`: a roda girando.
 * `logo`: o id da moeda cuja logo do PACOTE a linha mostra (14/12/2026); nada e baixado por ela (sem `ativoDaLogo`), e sem o
 * arquivo no pacote ficam as letras. Null: as letras, como antes.
 */
@Composable
private fun LinhaDaBuscaNaRede(ativo: AtivoRecebivel, logo: String? = null, nota: String? = null, conferindo: Boolean = false, acao: () -> Unit) {
    Row(
        Modifier.fillMaxWidth().heightIn(min = Altura.linha).clickable(onClick = acao).padding(horizontal = Espaco.margem),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
    ) {
        LogoDaMoeda(logo ?: ativo.coingecko, ativo.simbolo, 36.dp, rede = ativo.rede, redeCoingecko = ativo.redeCoingecko, anel = Paleta.corpo,
                    naoConferido = true, logoConfirmada = logo != null)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(ativo.simbolo, style = estilo(Tipo.linha), color = Paleta.tinta, maxLines = 1)
                SeloDeToken(if (ativo.custom) TipoDeSelo.custom else TipoDeSelo.naoVerificado)
            }
            NomeComRede(ativo.nome, ativo.redeNome)
            if (nota != null) Text(nota, style = estilo(Tipo.nota), color = Paleta.tintaApagada)
        }
        if (conferindo) Girando(Paleta.tintaSuave, 20.dp)
    }
}

/** O nome da moeda, que encolhe primeiro, e a rede inteira depois dele. */
@Composable
private fun NomeComRede(nome: String, rede: String?) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text(nome, style = estilo(Tipo.nota), color = Paleta.tintaSuave, maxLines = 1, overflow = TextOverflow.Ellipsis,
             modifier = Modifier.weight(1f, fill = false))
        if (rede != null) Text(" · $rede", style = estilo(Tipo.nota), color = Paleta.tintaSuave, maxLines = 1, softWrap = false)
    }
}

/** T3: a rota, com a divisao entre provedores e as outras cotacoes da rodada. */
@Composable
internal fun FolhaDaRota(cotacao: RetratoDaTroca.Cotacao, aoFechar: () -> Unit, aoUsar: (String) -> Unit) {
    Folha(cotacao.tituloDaRota, aoFechar) { _ ->
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = Espaco.margem).padding(bottom = Espaco.lg),
               verticalArrangement = Arrangement.spacedBy(Espaco.sm)) {
            for (perna in cotacao.pernas) {
                Row(Modifier.heightIn(min = 44.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                    LogoDoProvedor(perna.provedor, 28.dp)
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(perna.provedor, style = estilo(Tipo.linha), color = Paleta.tinta)
                        Text(if (cotacao.pernas.size > 1) t("%lld%% do valor", Math.round(perna.fracao * 100)) else t("Rota de agora"),
                             style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                    }
                    Text(perna.recebe, style = estilo(Tipo.nota), color = Paleta.tinta)
                }
            }
            Text(cotacao.explicacao, style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.xs))
            if (cotacao.alternativas.isNotEmpty()) {
                Text(t("Outras cotações"), style = estilo(Tipo.cabecalho), color = Paleta.tinta, modifier = Modifier.padding(top = Espaco.md))
                Text(t("O mínimo garantido de cada provedor, pelo valor inteiro. Escolha outro se preferir: na revisão ele é cotado, conferido e simulado de novo."),
                     style = estilo(Tipo.nota), color = Paleta.tintaApagada)
                for (alternativa in cotacao.alternativas) {
                    Row(Modifier.heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                        LogoDoProvedor(alternativa.provedor, 28.dp)
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(alternativa.provedor, style = estilo(Tipo.linha), color = Paleta.tinta)
                            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                Text(alternativa.garante, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                                alternativa.diferenca?.let { Text(it, style = estilo(Tipo.nota), color = if (it.startsWith("+")) Paleta.alta else Paleta.tintaApagada) }
                            }
                        }
                        if (alternativa.usar) {
                            Box(Modifier.height(32.dp).clip(CircleShape).background(Paleta.controle).clickable { aoUsar(alternativa.provedor) }
                                    .padding(horizontal = Espaco.sm), contentAlignment = Alignment.Center) {
                                Text(t("Usar"), style = estilo(Tipo.rotulo), color = Paleta.tinta)
                            }
                        }
                    }
                }
            }
        }
    }
}
