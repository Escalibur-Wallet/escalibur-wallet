package app.escalibur.wallet.ui.receber

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.ui.comp.BotaoTerciario
import app.escalibur.wallet.ui.objetos
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Espaco
import kotlinx.coroutines.delay
import org.json.JSONObject

/**
 * A pesquisa geral de moedas, a mesma em Receber e no Mercado (o `CoinSearchResults` do iOS): o que o CoinGecko (ou a lista
 * embarcada) acha para o texto, pelo nucleo ("receber.buscar"), que nao manda ao CoinGecko o texto que parece palavras de
 * carteira ou chave privada.
 */
internal class BuscaGeral {
    var tentativa by mutableIntStateOf(0)
    var resposta by mutableStateOf<Pair<String, JSONObject?>?>(null)

    companion object {
        /** Um teto acima de qualquer chave, como no iOS. */
        const val TETO = 128
    }
}

/** Uma pergunta por texto (2 caracteres ou mais), depois de uma pausa curta na digitacao. `termo`: o texto sem as pontas. */
@Composable
internal fun lembrarBuscaGeral(termo: String): BuscaGeral {
    val busca = remember { BuscaGeral() }
    LaunchedEffect(termo.lowercase(), busca.tentativa) {
        if (termo.length < 2) return@LaunchedEffect
        busca.resposta = null
        delay(350)
        busca.resposta = termo.lowercase() to runCatching { Api.objeto("receber.buscar", JSONObject().put("texto", termo)) }.getOrNull()
    }
    return busca
}

/** Os ids achados para o texto, na ordem da resposta, quando ela ja chegou (o Mercado mostra a linha da lista de quem casou so pelo id). */
internal fun BuscaGeral.idsAchados(termo: String): List<String> {
    if (termo.length < 2) return emptyList()
    val r = resposta?.takeIf { it.first == termo.lowercase() }?.second?.takeIf { it.optString("estado") == "ok" } ?: return emptyList()
    val lista = r.optJSONArray("resultados") ?: return emptyList()
    return (0 until lista.length()).mapNotNull { lista.optJSONObject(it)?.optString("id")?.takeIf(String::isNotEmpty) }
}

/**
 * Os achados fora do que a tela ja mostra em cima, com as linhas que brilham enquanto a resposta chega. `listadas`: os ids do
 * CoinGecko das moedas que ja aparecem; `nadaListado`: nada em cima casou com o texto. `separarVerificadas` (so o Mercado): as
 * da lista verificada fora das maiores entram antes do titulo "fora da lista verificada", sem titulo, como no iOS.
 * `textoDaFalha`: o aviso quando as fontes nao respondem (nulo: o de Receber, "so as moedas verificadas"). `inerte`: a linha que
 * nao abre nada (no Mercado, a achada so pelo CoinPaprika numa carteira so de observar), sem toque e sem a seta.
 */
internal fun LazyListScope.resultadosDaBuscaGeral(
    busca: BuscaGeral, termo: String, listadas: Set<String>, nadaListado: Boolean, separarVerificadas: Boolean = false,
    textoDaFalha: String? = null, inerte: (ResultadoDaBusca) -> Boolean = { false },
    aoEscolher: (ResultadoDaBusca) -> Unit,
) {
    if (termo.length < 2) return
    val atual = busca.resposta?.takeIf { it.first == termo.lowercase() }
    val r = atual?.second
    when {
        atual == null -> {
            item { TituloDeSecao(t("Mais moedas, fora da lista verificada")) }
            items(3) { LinhaEsperando() }
        }
        r == null || r.optString("estado") == "falhou" -> item {
            Column(Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.md)) {
                NotaDaBusca(textoDaFalha ?: t("O CoinGecko não respondeu agora. Aparecem só as moedas verificadas."))
                BotaoTerciario(t("Buscar de novo")) { busca.tentativa++ }
            }
        }
        r.optString("estado") == "frase" -> item {
            Box(Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.md)) {
                NotaDaBusca(t("Isto parece o começo das palavras de uma carteira, e a busca não saiu do celular. As palavras só se digitam ao importar uma carteira."))
            }
        }
        r.optString("estado") == "chave" -> item {
            Box(Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.md)) {
                NotaDaBusca(t("Isto parece uma chave privada, e a busca não saiu do celular. Não mostre essa chave a ninguém."))
            }
        }
        else -> {
            val achados = r.getJSONArray("resultados").objetos()
                .map {
                    ResultadoDaBusca(it.getString("id"), it.getString("simbolo"), it.getString("nome"),
                                     if (it.has("posicao") && !it.isNull("posicao")) it.getInt("posicao") else null, it.optBoolean("verificada"))
                }
                .filter { it.id !in listadas }
            val (verificadas, fora) = achados.partition { separarVerificadas && it.verificada }
            items(verificadas, key = { "v" + it.id }) { achado -> LinhaDoResultado(achado, aoTocar = if (inerte(achado)) null else ({ aoEscolher(achado) })) }
            if (fora.isNotEmpty()) {
                item { TituloDeSecao(t("Mais moedas, fora da lista verificada")) }
                items(fora, key = { "b" + it.id }) { achado -> LinhaDoResultado(achado, aoTocar = if (inerte(achado)) null else ({ aoEscolher(achado) })) }
            } else if (verificadas.isEmpty() && nadaListado) {
                item { Box(Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.md)) { NotaDaBusca(t("Nenhuma moeda com esse nome ou símbolo.")) } }
            }
        }
    }
}
