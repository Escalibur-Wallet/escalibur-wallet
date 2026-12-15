package app.escalibur.wallet.ui.carteira

import androidx.compose.runtime.Immutable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.nucleo.Eventos
import app.escalibur.wallet.ui.objetos
import app.escalibur.wallet.ui.textos
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.withContext
import kotlinx.coroutines.launch
import org.json.JSONObject
import java.util.Date

/** Uma rede onde a carteira tem o ativo da linha. */
@Immutable
data class Posicao(
    val rede: String, val redeNome: String, val ativo: String, val quantidade: String, val disponivel: String,
    val casas: Int, val contrato: String?,
    /** O ultimo saldo conhecido, nao lido agora (pentest de 15/12/2026, D12): so aparece, apagado; nada se envia nem se troca por ele. */
    val naoLida: Boolean = false,
    /** Pentest de 15/12/2026, L1: sem leitura de verdade ha mais de 6 horas, a hora dela: fora do total, e a pagina diz desde quando. */
    val naoLidaDesde: Date? = null,
)

/** Um ativo na lista: o mesmo ativo em varias redes vira uma linha so. */
@Immutable
data class Linha(
    val id: String, val simbolo: String, val nome: String, val coingecko: String?, val estavel: Boolean,
    val posicoes: List<Posicao>, val preco: Double?, val variacao24h: Double?, val valor: Double?, val casas: Int,
    val total: String, val reconhecido: Boolean, val custom: Boolean, val conferido: Boolean,
    /** O id do grafico: o da lista ou, no token reconhecido, o que o CoinGecko deu ao contrato. */
    val grafico: String? = coingecko,
    /** A logo embarcada: a da moeda da lista ou, no reconhecido, a da moeda que ele e quando a lista embarcada confirma o contrato. */
    val logo: String? = coingecko,
    /** Token que chegou sozinho e o dono nunca trocou: o valor e estimativa de uma fonte so, fora do total (C1). */
    val foraDoTotal: Boolean = false,
    /** A moeda custom imita uma protegida: o selo vira "Suspeito" (C3). */
    val imita: Boolean = false,
    /** As redes em que a carteira recebe esta moeda, com saldo ou nao: a pergunta "Em qual rede receber?". Vazio: as da linha. */
    val receber: List<Posicao> = emptyList(),
    /** O preco e o ultimo conhecido, desta hora (mais de 20 minutos): o valor fica, com a hora no lugar da variacao, e nunca
     *  "sem preco" para quem ja teve preco ha menos de um dia (pedido do dono, 15/12/2026). null: recente. */
    val desde: Date? = null,
    /** Nenhuma posicao foi lida agora (`Posicao.naoLida`): a linha fica apagada (pentest de 15/12/2026, D12). */
    val naoLida: Boolean = false,
)

/** Um token fora da lista conferida. */
@Immutable
data class Outro(
    val id: String, val simbolo: String, val nome: String, val rede: String, val quantidade: String, val casas: Int,
    val preco: Double?, val valor: Double?, val suspeito: Boolean, val variacao24h: Double? = null,
    /** O id da moeda que a lista embarcada confirma pelo contrato: o preco e o grafico pelo id. */
    val idDoCatalogo: String? = null,
    /** A logo embarcada que o token pode mostrar, conferida pelo nucleo (sem alto risco, suspeita nem imitacao). */
    val logoConfirmada: String? = null,
    /** O valor e estimativa de uma fonte so, fora do total: o token so chegou (C1). */
    val foraDoTotal: Boolean = true,
    /** C5: o nome da ponte do embrulhado isento de imitacao, ao lado da rede ("na Polygon · Wormhole"), como no iOS. */
    val ponte: String? = null,
    /** O preco e o ultimo conhecido, desta hora (`Linha.desde`). */
    val desde: Date? = null,
)

@Immutable
data class Retrato(
    val carteira: String?, val linhas: List<Linha>, val todasAsLinhas: List<Linha>, val outros: List<Outro>, val suspeitos: List<Outro>,
    val total: Double, val variacao24h: Double, val variacao24hPct: Double, val carregando: Boolean, val falhas: List<String>,
    val atualizado: Date?, val semRede: Boolean, val tokensDesconhecidos: Int, val moeda: String, val bitcoin: Map<String, Double>,
    /** Os outros sem suspeita, escondidos ou nao: o Gerenciar ativos lista todos. */
    val todosOsOutros: List<Outro> = emptyList(),
    /** O valor estimado dos tokens a mostra que ficaram fora do total, e quantos sao: a linha discreta sob o total. */
    val valorForaDoTotal: Double = 0.0,
    val tokensForaDoTotal: Int = 0,
    /** Algum saldo desta leitura ainda pode chegar (as novas tentativas incluidas): sem isto, o Enviar ja pode dizer "nada para
     *  enviar", sem esperar as cotacoes (09/12/2026). Antes do primeiro retrato, vale o `carregando`. */
    val lendoSaldos: Boolean = carregando,
    /** O preco desatualizado mais velho entre os que entram no total: o aviso sob o total diz de quando sao (15/12/2026). */
    val precosDe: Date? = null,
) {
    /** Um valor na moeda do app levado para outra unidade, pela cotacao do bitcoin. */
    fun converter(valor: Double, unidade: String): Double? {
        val btcNaMoeda = bitcoin[moeda] ?: return if (unidade == moeda) valor else null
        if (btcNaMoeda <= 0) return if (unidade == moeda) valor else null
        if (unidade == "btc") return valor / btcNaMoeda
        val btcNaUnidade = bitcoin[unidade] ?: return null
        return valor * btcNaUnidade / btcNaMoeda
    }

    companion object {
        // Antes do primeiro retrato do nucleo: carregando, para a carteira mostrar o esqueleto e nao "vazia".
        val vazio = Retrato(null, emptyList(), emptyList(), emptyList(), emptyList(), 0.0, 0.0, 0.0, true, emptyList(), null, false, 0, "usd", emptyMap())

        private fun linha(json: JSONObject) = Linha(
            id = json.getString("id"), simbolo = json.getString("simbolo"), nome = json.getString("nome"),
            coingecko = json.optString("coingecko").takeIf { it.isNotEmpty() && it != "null" }, estavel = json.optBoolean("estavel"),
            posicoes = json.getJSONArray("posicoes").objetos().map(::posicao),
            preco = if (json.has("preco")) json.getDouble("preco") else null,
            variacao24h = if (json.has("variacao24h")) json.getDouble("variacao24h") else null,
            valor = if (json.has("valor")) json.getDouble("valor") else null,
            casas = json.getInt("casas"), total = json.getString("total"), reconhecido = json.optBoolean("reconhecido"),
            custom = json.optBoolean("custom"), conferido = json.optBoolean("conferido", true),
            grafico = json.optString("grafico").takeIf { it.isNotEmpty() && it != "null" },
            logo = json.optString("logo").takeIf { it.isNotEmpty() && it != "null" },
            foraDoTotal = json.optBoolean("foraDoTotal"), imita = json.optBoolean("imita"),
            receber = json.optJSONArray("receber").objetos().map(::posicao),
            desde = if (json.has("desde")) Date(json.getLong("desde")) else null,
            naoLida = json.optBoolean("naoLida"),
        )

        private fun posicao(json: JSONObject) = Posicao(
            json.getString("rede"), json.getString("redeNome"), json.getString("ativo"), json.getString("quantidade"),
            json.getString("disponivel"), json.getInt("casas"), json.optString("contrato").takeIf { c -> c.isNotEmpty() && c != "null" },
            naoLida = json.optBoolean("naoLida"),
            naoLidaDesde = if (json.has("naoLidaDesde")) Date(json.getDouble("naoLidaDesde").toLong()) else null,
        )

        private fun outro(json: JSONObject) = Outro(
            id = json.getString("id"), simbolo = json.getString("simbolo"), nome = json.getString("nome"), rede = json.getString("rede"),
            quantidade = json.getString("quantidade"), casas = json.getInt("casas"),
            preco = if (json.has("preco")) json.getDouble("preco") else null, valor = if (json.has("valor")) json.getDouble("valor") else null,
            suspeito = json.optBoolean("suspeito"), variacao24h = if (json.has("variacao24h")) json.getDouble("variacao24h") else null,
            idDoCatalogo = json.optString("idDoCatalogo").takeIf { it.isNotEmpty() },
            logoConfirmada = json.optString("logoConfirmada").takeIf { it.isNotEmpty() },
            foraDoTotal = json.optBoolean("foraDoTotal", true),
            ponte = json.optString("ponte").takeIf { it.isNotEmpty() && it != "null" },
            desde = if (json.has("desde")) Date(json.getLong("desde")) else null,
        )

        fun de(json: JSONObject): Retrato {
            val bitcoin = json.optJSONObject("bitcoin")
            return Retrato(
                carteira = json.optString("carteira").takeIf { it.isNotEmpty() && it != "null" },
                linhas = json.getJSONArray("linhas").objetos().map(::linha),
                todasAsLinhas = json.getJSONArray("todasAsLinhas").objetos().map(::linha),
                outros = json.getJSONArray("outros").objetos().map(::outro),
                suspeitos = json.getJSONArray("suspeitos").objetos().map(::outro),
                total = json.optDouble("total", 0.0), variacao24h = json.optDouble("variacao24h", 0.0),
                variacao24hPct = json.optDouble("variacao24hPct", 0.0), carregando = json.optBoolean("carregando"),
                falhas = json.optJSONArray("falhas").textos(),
                atualizado = if (json.has("atualizado")) Date(json.getLong("atualizado")) else null,
                semRede = json.optBoolean("semRede"), tokensDesconhecidos = json.optInt("tokensDesconhecidos"),
                moeda = json.optString("moeda", "usd"),
                bitcoin = bitcoin?.keys()?.asSequence()?.associateWith { bitcoin.getDouble(it) } ?: emptyMap(),
                todosOsOutros = json.optJSONArray("todosOsOutros")?.objetos()?.map(::outro).orEmpty(),
                valorForaDoTotal = json.optDouble("valorForaDoTotal", 0.0), tokensForaDoTotal = json.optInt("tokensForaDoTotal"),
                lendoSaldos = json.optBoolean("lendoSaldos", json.optBoolean("carregando")),
                precosDe = if (json.has("precosDe")) Date(json.getLong("precosDe")) else null,
            )
        }
    }
}

/** Os saldos da carteira em uso, como a interface ve. Cada rede que chega atualiza o retrato. */
object Saldos {
    var retrato by mutableStateOf(Retrato.vazio)
        private set
    private val escopo = CoroutineScope(SupervisorJob() + Dispatchers.Main)

    init {
        escopo.launch {
            // Ler o retrato fora da linha principal, e so o mais novo: com muitas redes chegando juntas,
            // ler cada um na linha principal travava o toque (ANR digitando o PIN).
            Eventos.eventos.filter { it.nome == "saldos" }
                .map { evento -> runCatching { Retrato.de(JSONObject(evento.json)) }.getOrNull() }
                .flowOn(Dispatchers.Default)
                .conflate()
                .collect { novo ->
                    if (novo != null) retrato = novo
                    // No maximo uns cinco retratos por segundo: cada um redesenha a carteira inteira,
                    // e com muitas redes chegando juntas a linha principal nao respirava.
                    kotlinx.coroutines.delay(200)
                }
        }
    }

    suspend fun mostrar() {
        runCatching { retrato = lido(Api.objeto("saldos.mostrar")) }
    }

    // So os precos, na moeda de agora, para os saldos da tela (depois de trocar a moeda).
    suspend fun atualizarPrecos() {
        runCatching { retrato = lido(Api.objeto("saldos.precos")) }
    }

    suspend fun atualizar(forcar: Boolean) {
        runCatching { retrato = lido(Api.objeto("saldos.atualizar", JSONObject().put("forcar", forcar))) }
    }

    private suspend fun lido(json: JSONObject): Retrato = withContext(Dispatchers.Default) { Retrato.de(json) }

    /** A linha ainda espera a cotacao: no lugar do valor, a barra que brilha. */
    fun esperandoPreco(linha: Linha): Boolean = linha.preco == null && (retrato.carregando || (linha.coingecko != null && !retrato.semRede))
}
