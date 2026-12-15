package app.escalibur.wallet.ui.receber

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.ui.Formato
import app.escalibur.wallet.ui.carteira.SeloDeToken
import app.escalibur.wallet.ui.carteira.TipoDeSelo
import app.escalibur.wallet.ui.comp.Icone
import app.escalibur.wallet.ui.comp.Icones
import app.escalibur.wallet.ui.comp.LogoDaMoeda
import app.escalibur.wallet.ui.objetos
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Altura
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import org.json.JSONArray
import org.json.JSONObject

// O contrato colado numa busca de moeda (pedido do dono, 14/12/2026), nas cinco telas: Receber, Mercado, a escolha do token da
// troca, Enviar e os alertas. O nucleo (`tokens.porContrato`, o `ContractLookup` do Kit) acha a moeda sem rede nenhuma: a lista
// verificada, as custom, o que a carteira tem ou ja usou numa troca e a lista de dentro do app. A leitura na rede so sai no toque
// na linha de buscar na rede, que abre o Adicionar moeda.

/**
 * Uma linha do contrato colado. `tipo`: "listed" (a lista verificada), "custom", "held" (a carteira tem, fora da lista), "traded"
 * (usada numa troca), "catalog" (a lista de dentro do app) ou "unknown" (buscar na rede, sem `ativo`).
 */
data class LinhaDoContrato(
    val id: String, val tipo: String, val ativo: AtivoRecebivel?, val ativoJson: JSONObject?, val moeda: String?,
    val logoConfirmada: Boolean, val imita: Boolean, val redes: List<String>, val rede: String?, val redeNome: String?,
    val contrato: String, val contratoCurto: String, val quantidade: String?, val casas: Int?,
) {
    val desconhecido: Boolean get() = tipo == "unknown"

    companion object {
        fun de(j: JSONObject): LinhaDoContrato {
            val ativo = j.optJSONObject("ativo")
            val redes = j.optJSONArray("redes") ?: JSONArray()
            return LinhaDoContrato(
                j.getString("id"), j.getString("tipo"), ativo?.let(AtivoRecebivel::de), ativo, j.opcional("moeda"),
                j.optBoolean("logoConfirmada"), j.optBoolean("imita"), (0 until redes.length()).map { redes.getString(it) },
                j.opcional("rede"), j.opcional("redeNome"), j.getString("contrato"), j.getString("contratoCurto"),
                j.opcional("quantidade"), if (j.has("casas") && !j.isNull("casas")) j.getInt("casas") else null,
            )
        }
    }
}

/** A resposta para um texto: `contrato` diz se a tela troca a busca por nome pelas `linhas`. */
data class BuscaPorContrato(val texto: String, val contrato: Boolean, val linhas: List<LinhaDoContrato>)

/**
 * O contrato colado, perguntado ao nucleo a cada texto (sem rede: so o que o aparelho ja tem). `tela`: "receber", "mercado",
 * "alertas", "enviar" ou "troca" (com `rede`, as `redes` da troca, `vende` e `excluir`). Nil enquanto o texto de agora nao foi
 * respondido; a resposta de um texto anterior nunca vale para o de agora.
 */
@Composable
internal fun lembrarBuscaPorContrato(
    texto: String, tela: String, rede: String? = null, redes: List<String> = emptyList(), vende: Boolean = false, excluir: String? = null,
    versao: Any? = null,
): BuscaPorContrato? {
    val termo = texto.trim()
    var resposta by remember { mutableStateOf<BuscaPorContrato?>(null) }
    LaunchedEffect(termo, tela, rede, redes, vende, excluir, versao) {
        if (termo.length < 25) {
            resposta = BuscaPorContrato(termo, false, emptyList())
            return@LaunchedEffect
        }
        val pedido = JSONObject().put("texto", termo).put("tela", tela).put("vende", vende).put("redes", JSONArray(redes))
        if (rede != null) pedido.put("rede", rede)
        if (excluir != null) pedido.put("excluir", excluir)
        val r = runCatching { Api.objeto("tokens.porContrato", pedido) }.getOrNull()
        resposta = BuscaPorContrato(termo, r?.optBoolean("contrato") == true, r?.optJSONArray("linhas").objetos().map(LinhaDoContrato::de))
    }
    return resposta?.takeIf { it.texto == termo }
}

/** O texto de agora e um contrato (ou emissor) e nao segredo: a tela mostra so as linhas dele. */
internal fun BuscaPorContrato?.ehContrato(texto: String): Boolean = this != null && contrato && this.texto == texto.trim()

/** As linhas do contrato colado numa lista; sem nenhuma, a nota. `trocaNota`: a frase no lugar da de sempre (os alertas). */
internal fun LazyListScope.linhasDoContrato(
    busca: BuscaPorContrato, anel: Color = Paleta.corpo, nota: String? = null, aoTocar: (LinhaDoContrato) -> Unit,
) {
    if (busca.linhas.isEmpty()) {
        item(key = "contrato-nada") {
            Text(nota ?: t("Nenhuma moeda com este contrato."), style = estilo(Tipo.nota), color = Paleta.tintaApagada,
                 modifier = Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.md))
        }
    }
    items(busca.linhas, key = { "contrato-" + it.id }) { linha -> LinhaDoContratoColado(linha, anel) { aoTocar(linha) } }
}

/**
 * Uma linha: a da lista verificada como em qualquer lugar (a logo dela, sem selo); a custom com o selo dela (ou o de suspeita,
 * se imita uma protegida); a de fora da lista com o selo de nao verificada e so a logo que vai dentro do app pelo id que a lista
 * de dentro confirma (nada e baixado por um contrato colado); e a de buscar na rede com o contrato encurtado.
 */
@Composable
internal fun LinhaDoContratoColado(linha: LinhaDoContrato, anel: Color = Paleta.corpo, aoTocar: () -> Unit) {
    Row(
        Modifier.fillMaxWidth().clickable(onClick = aoTocar).heightIn(min = Altura.linha).padding(horizontal = Espaco.margem),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
    ) {
        val ativo = linha.ativo
        if (ativo == null) {
            Box(Modifier.size(36.dp).clip(CircleShape).background(Paleta.controle), contentAlignment = Alignment.Center) {
                Icone(Icones.busca, Paleta.tinta, tamanho = 15.dp)
            }
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(t("Buscar este contrato na rede"), style = estilo(Tipo.linha), color = Paleta.tinta, maxLines = 2)
                Text(linha.contratoCurto + (linha.redeNome?.let { " · $it" } ?: ""), style = estilo(Tipo.monoPequeno),
                     color = Paleta.tintaSuave, maxLines = 1)
            }
            Icone(Icones.avancar, Paleta.tintaApagada, tamanho = 14.dp)
            return@Row
        }
        val listada = linha.tipo == "listed"
        if (listada) {
            LogoDaMoeda(ativo.coingecko, ativo.simbolo, 36.dp, anel = anel, rede = ativo.rede, redeCoingecko = ativo.redeCoingecko)
        } else {
            // Sem `ativoDaLogo`: so a logo do pacote, nunca a de fora pelo contrato.
            LogoDaMoeda(linha.moeda.takeIf { linha.logoConfirmada }, ativo.simbolo, 36.dp, anel = anel, rede = ativo.rede,
                        redeCoingecko = ativo.redeCoingecko, naoConferido = true, logoConfirmada = linha.logoConfirmada)
        }
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(ativo.simbolo, style = estilo(Tipo.linha), color = Paleta.tinta, maxLines = 1)
                when {
                    listada -> {}
                    linha.tipo == "custom" -> SeloDeToken(if (linha.imita) TipoDeSelo.suspeito else TipoDeSelo.custom)
                    else -> SeloDeToken(TipoDeSelo.naoVerificado)
                }
            }
            Text(t("%@ na %@", ativo.nome, ativo.redeNome), style = estilo(Tipo.nota), color = Paleta.tintaSuave, maxLines = 1)
        }
        val quantidade = linha.quantidade
        val casas = linha.casas
        if (quantidade != null && casas != null) {
            Text(Formato.cripto(quantidade, casas), style = estilo(Tipo.nota), color = Paleta.tinta)
        } else {
            Icone(Icones.avancar, Paleta.tintaApagada, tamanho = 14.dp)
        }
    }
}
