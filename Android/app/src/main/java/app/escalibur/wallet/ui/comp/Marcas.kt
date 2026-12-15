package app.escalibur.wallet.ui.comp

import app.escalibur.wallet.ui.tema.Raio
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.Density
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.Outline
import androidx.compose.ui.geometry.Rect
import android.content.Context
import android.graphics.BitmapFactory
import android.util.LruCache
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.FilterQuality
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.escalibur.wallet.ui.tema.Paleta

/** A marca do app: a espada do Escalibur, quase preta, no lima (24/10/2026, antes rosa), em proporcao com o icone de 1024 pontos. */
@Composable
fun SeloDaCarteira(tamanho: Dp = 44.dp, fundo: Color = Paleta.acento, modifier: Modifier = Modifier) {
    Canvas(modifier.size(tamanho).clip(RoundedCornerShape(tamanho * 0.2237f))) {
        val w = size.width
        val h = size.height
        drawRect(fundo)
        val aco = Color(0xFF0B0B0C)
        fun retangulo(x: Float, y: Float, largura: Float, altura: Float) =
            drawRect(aco, Offset(x * w, y * h), Size(largura * w, altura * h))
        retangulo(0.4297f, 0.2900f, 0.1406f, 0.0615f) // pomo
        retangulo(0.4639f, 0.3516f, 0.0723f, 0.1436f) // punho
        retangulo(0.2041f, 0.4951f, 0.5918f, 0.0498f) // guarda
        retangulo(0.4375f, 0.5449f, 0.1250f, 0.4551f) // lamina
    }
}

/** Os logos embarcados (assets/logos, os mesmos do iOS), lidos uma vez cada. */
object Logos {
    private val cache = LruCache<String, ImageBitmap>(160)
    /** Os nomes que nao estao no pacote, com limite: ids da busca e dos avisos nao crescem a lista sem fim. */
    private val ausentes = LruCache<String, Unit>(512)

    /** "logo-<id do CoinGecko>", "rede-<rede>" ou "provedor-<nome>": so minusculas, numeros e hifen, nada de barra nem ponto no caminho. */
    private val nomeValido = Regex("(logo|rede|provedor)-[a-z0-9-]{1,100}")

    fun imagem(contexto: Context, nome: String): ImageBitmap? {
        if (!nomeValido.matches(nome)) return null
        cache.get(nome)?.let { return it }
        if (ausentes.get(nome) != null) return null
        val imagem = listOf("png", "jpg").firstNotNullOfOrNull { extensao ->
            runCatching { contexto.assets.open("logos/$nome.$extensao").use { BitmapFactory.decodeStream(it)?.asImageBitmap() } }.getOrNull()
        }
        if (imagem == null) ausentes.put(nome, Unit) else cache.put(nome, imagem)
        return imagem
    }

    /** Logos escuros que somem no preto ganham um disco claro atras. */
    val escuros = setOf("ripple", "stellar")

    // MARK: A logo de fora (decisao do dono, 28/11/2026)

    /** As baixadas, ja regravadas so com os pixels, na memoria; a regravada tambem fica no disco (`pasta`), pelo id da moeda. */
    private val baixadas = LruCache<String, ImageBitmap>(96)
    /** O teto da pasta das logos baixadas: as mais antigas saem. */
    const val TETO_DA_PASTA = 15L * 1024 * 1024

    /**
     * A pasta das logos baixadas (decisao do dono, 28/11/2026: baixar uma vez e mostrar sem rede): no no_backup do app, so dele
     * (fora do backup, sem acesso de outro app). O nome do arquivo sai so do id da moeda (resumo SHA-256), nunca da carteira.
     */
    private fun pasta(contexto: Context) = java.io.File(contexto.noBackupFilesDir, "logos-baixadas")

    private fun arquivo(contexto: Context, id: String): java.io.File? {
        if (!Regex("[a-z0-9-]{1,100}").matches(id)) return null
        val resumo = java.security.MessageDigest.getInstance("SHA-256").digest("logo:$id".toByteArray())
        return java.io.File(pasta(contexto), "moeda-" + resumo.joinToString("") { "%02x".format(it) } + ".png")
    }

    /** A menor largura de uma logo guardada que nao fica borrada no circulo da moeda (o `minimumWidth` do iOS). */
    const val MENOR_LARGURA = 96

    /** A marca de que a guardada pequena ja foi baixada de novo (e continuou pequena): nao e pedida outra vez. */
    private fun marcaDePequena(contexto: Context, id: String): java.io.File? =
        arquivo(contexto, id)?.let { java.io.File(it.parentFile, it.name + ".pequena") }

    /** A regravada do disco, conferida de novo como a baixada (`regravada`); ilegivel, como se nao existisse. */
    private fun doDisco(contexto: Context, id: String): ImageBitmap? = runCatching {
        val f = arquivo(contexto, id)?.takeIf { it.isFile } ?: return null
        if (f.length() > MAXIMO_DE_BYTES) return null
        val imagem = regravada(f.readBytes())?.asImageBitmap()
        if (imagem != null) f.setLastModified(System.currentTimeMillis())
        imagem
    }.getOrNull()

    private fun guardar(contexto: Context, id: String, png: ByteArray) {
        runCatching {
            val f = arquivo(contexto, id) ?: return
            f.parentFile?.mkdirs()
            val temporario = java.io.File(f.parentFile, f.name + ".novo")
            temporario.writeBytes(png)
            temporario.renameTo(f)
            val arquivos = pasta(contexto).listFiles()?.filter { it.isFile }?.sortedBy { it.lastModified() } ?: return
            var total = arquivos.sumOf { it.length() }
            for (velho in arquivos) {
                if (total <= TETO_DA_PASTA) break
                total -= velho.length()
                velho.delete()
            }
        }
    }

    /** O contexto do app, para o apagar tudo, que nao vem de uma tela. */
    @Volatile private var doApp: Context? = null

    fun iniciar(contexto: Context) { doApp = contexto.applicationContext }

    /** Apagar tudo (e a ultima carteira que sai): a pasta das logos baixadas vai junto. */
    fun apagarDisco() {
        doApp?.let { contexto -> runCatching { pasta(contexto).deleteRecursively() } }
        baixadas.evictAll()
        falhas.evictAll()
    }
    /**
     * O recuo: o que falhou nao e pedido de novo antes do prazo, nunca em laco a cada redesenho. O prazo cresce a cada falha seguida
     * da mesma logo (`RECUOS_MS`) e a logo que chega zera (pedido do dono, 14/12/2026: antes eram 5 min ja na primeira falha, e um
     * prazo estourado numa rede lenta deixava a moeda nas letras por 5 min). A mesma regra do iOS (`ImageLoader.retryDelays`).
     */
    private class Recuo(val ate: Long, val vezes: Int)
    private val falhas = LruCache<String, Recuo>(512)
    /** Depois da 1a, da 2a e da 3a falha em diante: 20 s, 60 s e 5 min. */
    private val RECUOS_MS = longArrayOf(20_000L, 60_000L, 300_000L)

    /**
     * A marca da ultima lista do Mercado (a hora dela, "mercado.lista"): a logo que ainda nao tinha endereco (a lista veio do
     * CoinPaprika, sem logo) e pedida de novo quando chega uma lista nova (14/12/2026).
     */
    var marcaDaLista by androidx.compose.runtime.mutableStateOf("")
    const val MAXIMO_DE_BYTES = 160 * 1024
    const val MAIOR_LADO = 2048
    const val LADO_MOSTRADO = 256

    /** A ja baixada nesta abertura, sem pedir nada. */
    fun baixada(id: String): ImageBitmap? = baixadas.get(id)

    /**
     * A logo de fora de um token: o nucleo confere a regra (contrato confirmado pela lista embarcada, sem alto risco, suspeita
     * nem imitacao), baixa do CoinGecko so dos hosts da lista e entrega os bytes ja remontados pelo leitor rigido. Aqui,
     * de novo: o teto de bytes, os bytes magicos de PNG ou JPEG, a dimensao lida so do cabecalho, e so entao o
     * BitmapFactory, reduzido, regravado em PNG so com os pixels. Falha: null, e as letras.
     */
    suspend fun baixar(contexto: Context, id: String, ativo: String?): ImageBitmap? {
        baixadas.get(id)?.let { return it }
        val agora = System.currentTimeMillis()
        val anterior = falhas.get(id)
        if (anterior != null && agora < anterior.ate) return null
        // O nucleo ainda nao tem o endereco da logo desta moeda do Mercado ("semEndereco"): nao e falha, e a logo e pedida de
        // novo com a proxima lista (`marcaDaLista`).
        var semEndereco = false
        val imagem = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            // Ja baixada antes: do disco, sem rede. A guardada de menos de 96 px (a miniatura de 25 px da busca, de antes de
            // 29/11/2026) conta como faltando uma vez, como no iOS: a grande e baixada de novo; sem ela, fica a pequena.
            val guardada = doDisco(contexto, id)
            if (guardada != null && (guardada.width >= MENOR_LARGURA || marcaDePequena(contexto, id)?.exists() == true)) return@withContext guardada
            // O token fora da lista pelo ativo (o nucleo confere a regra de novo); a moeda do Mercado pelo id.
            val resposta = runCatching {
                if (ativo != null) app.escalibur.wallet.nucleo.Api.objeto("saldos.logoDeFora", org.json.JSONObject().put("ativo", ativo))
                else app.escalibur.wallet.nucleo.Api.objeto("mercado.logo", org.json.JSONObject().put("id", id))
            }.getOrNull()
            if (ativo == null && resposta?.optString("semEndereco") == "true") {
                semEndereco = true
                return@withContext guardada
            }
            val bytes = resposta?.optString("imagem")?.takeIf { it.isNotEmpty() }
                ?.let { runCatching { android.util.Base64.decode(it, android.util.Base64.NO_WRAP) }.getOrNull() }
            val bitmap = bytes?.let(::regravada) ?: return@withContext guardada
            // So a regravada vai para o disco. Ainda pequena depois de baixada de novo: fica, com a marca, e nao e pedida outra vez.
            val saida = java.io.ByteArrayOutputStream()
            if (bitmap.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, saida)) {
                guardar(contexto, id, saida.toByteArray())
                runCatching { marcaDePequena(contexto, id)?.let { if (bitmap.width < MENOR_LARGURA) it.createNewFile() else it.delete() } }
            }
            bitmap.asImageBitmap()
        }
        when {
            imagem != null -> {
                falhas.remove(id)
                baixadas.put(id, imagem)
            }
            semEndereco -> Unit
            else -> {
                val vezes = (anterior?.vezes ?: 0) + 1
                falhas.put(id, Recuo(agora + RECUOS_MS[minOf(vezes, RECUOS_MS.size) - 1], vezes))
            }
        }
        return imagem
    }

    /** PNG ou JPEG pelos bytes magicos; GIF, WebP, HEIC, TIFF, ICO, SVG e o resto, nao. */
    fun ehPngOuJpeg(bytes: ByteArray): Boolean {
        val png = byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)
        return (bytes.size > 8 && bytes.copyOfRange(0, 8).contentEquals(png)) ||
            (bytes.size > 3 && bytes[0] == 0xFF.toByte() && bytes[1] == 0xD8.toByte() && bytes[2] == 0xFF.toByte())
    }

    /**
     * Os pixels da imagem, reduzida a no maximo 256 px e regravada num PNG novo, decodificado de novo: nada do arquivo baixado
     * (metadados, perfil de cor, blocos) chega a tela. A dimensao vem do cabecalho (`inJustDecodeBounds`) antes de qualquer
     * pixel, e a decodificacao ja sai reduzida (`inSampleSize`), com memoria limitada. Sem ImageDecoder (nada animado).
     */
    fun regravada(bytes: ByteArray): android.graphics.Bitmap? = runCatching {
        if (bytes.isEmpty() || bytes.size > MAXIMO_DE_BYTES || !ehPngOuJpeg(bytes)) return null
        val limites = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, limites)
        val largura = limites.outWidth
        val altura = limites.outHeight
        if (largura !in 1..MAIOR_LADO || altura !in 1..MAIOR_LADO) return null
        if (limites.outMimeType != "image/png" && limites.outMimeType != "image/jpeg") return null
        var amostra = 1
        while (maxOf(largura, altura) / (amostra * 2) >= LADO_MOSTRADO) amostra *= 2
        val opcoes = BitmapFactory.Options().apply {
            inSampleSize = amostra
            inPreferredConfig = android.graphics.Bitmap.Config.ARGB_8888
            inScaled = false
        }
        val lida = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opcoes) ?: return null
        val escala = minOf(1f, LADO_MOSTRADO.toFloat() / maxOf(lida.width, lida.height))
        val reduzida = if (escala < 1f) {
            android.graphics.Bitmap.createScaledBitmap(lida, maxOf(1, (lida.width * escala).toInt()), maxOf(1, (lida.height * escala).toInt()), true)
                .also { if (it !== lida) lida.recycle() }
        } else lida
        val saida = java.io.ByteArrayOutputStream()
        if (!reduzida.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, saida)) return null
        reduzida.recycle()
        val png = saida.toByteArray()
        BitmapFactory.decodeByteArray(png, 0, png.size, BitmapFactory.Options().apply { inScaled = false })
    }.getOrNull()
    /** Logos sem circulo proprio (o losango do ETH): vao num disco, com o glifo a 62%. */
    val soltos = setOf("ethereum", "solana", "tether", "weth")
}

/**
 * O logo de uma moeda, com o selo da rede quando o ativo nao esta na rede nativa dele (USDC na Base
 * leva selo; ETH na Ethereum nao), ou a contagem de redes. Token fora da lista nunca usa o logo que
 * ele mesmo declara: a do pacote (as maiores do CoinGecko, tools/catalogo/baixar-logos.py) ou, sem ela, a do CoinGecko
 * daquela moeda (`Logos.baixar`), so com o contrato confirmado pelo nucleo contra a lista embarcada (`logoConfirmada`) e
 * sem alto risco, suspeita nem imitacao (`TokenLogoPolicy`, decisao do dono de 28/11/2026). Senao, as letras.
 */
@Composable
fun LogoDaMoeda(
    coingecko: String?, simbolo: String = "", tamanho: Dp = 40.dp, modifier: Modifier = Modifier,
    rede: String? = null, redeCoingecko: String? = null, quantasRedes: Int = 1, anel: Color = Paleta.vazio,
    naoConferido: Boolean = false,
    /** O id ja foi conferido pelo nucleo contra a lista embarcada (`CoinList.confirms`): a linha reconhecida da Carteira. */
    logoConfirmada: Boolean = false,
    /** O ativo deste token na carteira: sem a logo no pacote, a de fora pelo nucleo (`Logos.baixar`), que confere a regra de novo. */
    ativoDaLogo: String? = null,
) {
    val contexto = LocalContext.current
    // Fora da lista, so com o id conferido pelo nucleo: o id lido na hora nao escolhe a logo de outra moeda (rodada 4).
    val doPacote = remember(coingecko, naoConferido, logoConfirmada) {
        if (naoConferido && !logoConfirmada) null else coingecko?.let { Logos.imagem(contexto, "logo-$it") }
    }
    // Sem a logo no pacote (so as grandes vao nele desde 28/11/2026): a baixada uma vez, do disco ou da rede. O token fora da
    // lista so com a logo confirmada pelo nucleo; a moeda da lista e do Mercado pelo id.
    val idDeFora = when {
        doPacote != null || coingecko == null -> null
        naoConferido -> if (logoConfirmada && ativoDaLogo != null) coingecko else null
        else -> coingecko
    }
    var deFora by androidx.compose.runtime.remember(idDeFora) {
        androidx.compose.runtime.mutableStateOf(idDeFora?.let { Logos.baixada(it) })
    }
    if (idDeFora != null && deFora == null) {
        // A moeda do Mercado (pelo id) pede de novo quando chega uma lista nova: a de antes podia ter vindo sem o endereco da logo
        // (14/12/2026). O token pelo ativo, nao.
        val marca = if (ativoDaLogo == null) Logos.marcaDaLista else ""
        androidx.compose.runtime.LaunchedEffect(idDeFora, marca) { deFora = Logos.baixar(contexto, idDeFora, ativoDaLogo) }
    }
    val imagem = doPacote ?: deFora
    Box(modifier.size(tamanho)) {
        when {
            imagem != null && coingecko in Logos.soltos -> Box(
                Modifier.size(tamanho).clip(CircleShape).background(Paleta.controle).padding(tamanho * 0.19f),
            ) { Image(imagem, null, Modifier.size(tamanho), contentScale = ContentScale.Fit, filterQuality = FilterQuality.High) }
            imagem != null -> Image(
                imagem, null,
                Modifier.size(tamanho).clip(CircleShape).background(if (coingecko in Logos.escuros) Paleta.discoDeLogo else Color.Transparent),
                contentScale = ContentScale.Fit, filterQuality = FilterQuality.High,
            )
            else -> Box(Modifier.size(tamanho).clip(CircleShape).background(Paleta.controle), contentAlignment = Alignment.Center) {
                val letras = simbolo.filter { it.code in 0x30..0x7A && it.isLetterOrDigit() }.take(2).uppercase()
                Text(letras.ifEmpty { "?" }, color = if (naoConferido) Paleta.tinta else Paleta.tintaSuave, fontWeight = FontWeight.SemiBold,
                     fontSize = (tamanho.value * 0.34f).sp)
            }
        }
        if (rede != null && redeCoingecko != null && redeCoingecko != coingecko) {
            SeloDaRede(rede, redeCoingecko, tamanho * 0.4f, anel, Modifier.align(Alignment.BottomEnd).offset(tamanho * 0.08f, tamanho * 0.08f))
        } else if (quantasRedes > 1) {
            Box(
                Modifier.align(Alignment.BottomEnd).offset(tamanho * 0.08f, tamanho * 0.08f).size(tamanho * 0.42f)
                    .clip(CircleShape).background(Paleta.controle).border(2.dp, anel, CircleShape),
                contentAlignment = Alignment.Center,
            ) {
                Text("$quantasRedes", color = Paleta.tinta, fontWeight = FontWeight.Bold, fontSize = (tamanho.value * 0.24f).sp)
            }
        }
    }
}

@Composable
fun SeloDaRede(rede: String, coingecko: String, tamanho: Dp = 16.dp, anel: Color = Paleta.vazio, modifier: Modifier = Modifier) {
    val contexto = LocalContext.current
    val imagem = remember(rede) { Logos.imagem(contexto, "rede-$rede") ?: Logos.imagem(contexto, "logo-$coingecko") }
    Box(modifier.size(tamanho).clip(CircleShape).border(2.dp, anel, CircleShape), contentAlignment = Alignment.Center) {
        when {
            rede == "base" -> Box(Modifier.size(tamanho).background(Color(0xFF0052FF)), contentAlignment = Alignment.Center) {
                Box(Modifier.size(tamanho * 0.38f).clip(RoundedCornerShape(tamanho * 0.06f)).background(Color.White))
            }
            imagem != null -> Image(
                imagem, null,
                Modifier.size(tamanho).background(if (rede == "xrpl" || rede == "stellar") Paleta.discoDeLogo else Paleta.controle),
                contentScale = ContentScale.Fit, filterQuality = FilterQuality.High,
            )
            else -> Box(Modifier.size(tamanho).background(Paleta.controle))
        }
    }
}

/**
 * A cor de um logo, para a fatia dele na distribuicao (o `LogoColor` do iOS): a cor saturada que
 * mais aparece num logo reduzido a 32 px; sem cor, um cinza visivel no fundo escuro.
 */
object CorDoLogo {
    private val guardadas = HashMap<String, Color>()

    fun de(contexto: Context, coingecko: String?): Color {
        val id = coingecko ?: return Paleta.tintaApagada
        guardadas[id]?.let { return it }
        val cor = Logos.imagem(contexto, "logo-$id")?.let(::calcular) ?: Paleta.tintaApagada
        guardadas[id] = cor
        return cor
    }

    private fun calcular(imagem: ImageBitmap): Color? {
        val lado = 32
        val reduzida = android.graphics.Bitmap.createScaledBitmap(imagem.asAndroidBitmap(), lado, lado, true)
        val saturadas = HashMap<Int, IntArray>()
        val neutras = HashMap<Int, IntArray>()
        for (y in 0 until lado) for (x in 0 until lado) {
            val p = reduzida.getPixel(x, y)
            if ((p ushr 24) <= 200) continue
            val r = (p shr 16) and 0xFF; val g = (p shr 8) and 0xFF; val b = p and 0xFF
            val alto = maxOf(r, g, b); val baixo = minOf(r, g, b)
            val chave = (r shr 4) shl 8 or ((g shr 4) shl 4) or (b shr 4)
            val mapa = if (alto > 40 && alto - baixo > 48) saturadas else neutras
            val e = mapa.getOrPut(chave) { IntArray(4) }
            e[0]++; e[1] += r; e[2] += g; e[3] += b
        }
        saturadas.values.maxByOrNull { it[0] }?.takeIf { it[0] >= 12 }?.let { return Color(it[1] / it[0] / 255f, it[2] / it[0] / 255f, it[3] / it[0] / 255f) }
        val cinza = neutras.values.maxByOrNull { it[0] } ?: return null
        // Preto some no fundo escuro; branco puro brilha demais. Cinza visivel.
        val nivel = ((cinza[1] + cinza[2] + cinza[3]).toFloat() / (cinza[0] * 3) / 255f).coerceIn(0.55f, 0.85f)
        return Color(nivel, nivel, nivel)
    }
}

/** A placa clara de metal (o destino do envio, o QR do Receber), com o canto de cima cortado (o LacquerPlate do iOS). */
class PlacaLaqueada(private val corte: Dp = 24.dp, private val raio: Dp = Raio.botao) : Shape {
    override fun createOutline(size: Size, layoutDirection: LayoutDirection, density: Density): Outline {
        val c = with(density) { corte.toPx() }
        val r = with(density) { raio.toPx() }
        val w = size.width
        val h = size.height
        return Outline.Generic(Path().apply {
            moveTo(r, 0f)
            lineTo(w - c, 0f)
            lineTo(w, c)
            lineTo(w, h - r)
            arcTo(Rect(w - 2 * r, h - 2 * r, w, h), 0f, 90f, false)
            lineTo(r, h)
            arcTo(Rect(0f, h - 2 * r, 2 * r, h), 90f, 90f, false)
            lineTo(0f, r)
            arcTo(Rect(0f, 0f, 2 * r, 2 * r), 180f, 90f, false)
            close()
        })
    }
}
