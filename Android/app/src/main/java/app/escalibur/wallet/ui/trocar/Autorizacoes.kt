package app.escalibur.wallet.ui.trocar

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextAlign
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.ui.ajustes.SecaoDeAjustes
import app.escalibur.wallet.ui.comp.BotaoSecundario
import app.escalibur.wallet.ui.comp.Cartao
import app.escalibur.wallet.ui.comp.Faixa
import app.escalibur.wallet.ui.comp.Girando
import app.escalibur.wallet.ui.comp.TelaComBarra
import app.escalibur.wallet.ui.comp.TipoDeFaixa
import app.escalibur.wallet.ui.principal.Navegacao
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import org.json.JSONObject

/**
 * Tela Autorizacoes (08/12/2026, como o `AllowancesView` do iOS): os contratos que podem gastar um token da carteira, com
 * Retirar pela revisao da troca (`approve(spender, 0)`). A leitura e o maior de duas fontes, e a retirada le de novo e
 * simula. A autorizacao que uma ordem aberta usa leva o aviso na linha e na revisao da retirada.
 */
@Composable
fun TelaDeAutorizacoes() {
    var linhas by remember { mutableStateOf<List<LinhaDaAutorizacao>?>(null) }
    var naoLidas by remember { mutableStateOf<List<String>>(emptyList()) }
    var podeRetirar by remember { mutableStateOf(false) }
    var leitura by remember { mutableIntStateOf(0) }
    // A leitura que falhou inteira (revisao final de 08/12/2026): a tela diz que nao leu e oferece tentar de novo. Antes ela
    // virava a lista vazia, e a tela dizia que nao havia autorizacao nenhuma.
    var falhou by remember { mutableStateOf(false) }
    LaunchedEffect(leitura) {
        val lido = runCatching { Api.objeto("troca.autorizacoes") }.getOrNull()
        falhou = lido == null
        linhas = lido?.optJSONArray("linhas")?.let { lista -> (0 until lista.length()).map { LinhaDaAutorizacao(lista.getJSONObject(it)) } } ?: emptyList()
        naoLidas = lido?.optJSONArray("naoLidas")?.let { lista -> (0 until lista.length()).map { lista.getString(it) } } ?: emptyList()
        podeRetirar = lido?.optBoolean("podeRetirar") ?: false
    }
    TelaComBarra({ Navegacao.fechar() }, titulo = t("Autorizações")) { espaco ->
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(espaco).padding(bottom = Espaco.lg)) {
            Text(t("Contratos que a Escalibur usa e que podem gastar um token seu. Retirar custa a taxa de uma transação."),
                 style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center,
                 modifier = Modifier.fillMaxWidth().padding(horizontal = Espaco.margem).padding(top = Espaco.md))
            val lista = linhas
            if (lista == null) {
                Girando(Paleta.tintaSuave, modifier = Modifier.align(Alignment.CenterHorizontally).padding(top = Espaco.xl))
                return@Column
            }
            if (falhou) {
                Faixa(TipoDeFaixa.cautela, t("Não deu para ler agora"), Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.lg))
                BotaoSecundario(t("Tentar de novo"), Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.sm)) {
                    linhas = null
                    leitura++
                }
                return@Column
            }
            if (lista.isEmpty() && naoLidas.isEmpty()) {
                Text(t("Nenhuma autorização aos contratos que a Escalibur usa."), style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center,
                     modifier = Modifier.fillMaxWidth().padding(top = Espaco.xl))
            }
            for ((rede, daRede) in lista.groupBy { it.redeNome }) {
                SecaoDeAjustes(rede) {
                    for (linha in daRede) LinhaDeAutorizacao(linha, podeRetirar, aoLerDeNovo = { leitura++ }) { leitura++ }
                }
            }
            if (naoLidas.isNotEmpty()) {
                Faixa(TipoDeFaixa.cautela, t("Não deu para ler agora: %@.", naoLidas.joinToString(", ")),
                      Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.lg))
                BotaoSecundario(t("Tentar de novo"), Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.sm)) { leitura++ }
            }
        }
    }
}

@Composable
private fun LinhaDeAutorizacao(linha: LinhaDaAutorizacao, podeRetirar: Boolean, aoLerDeNovo: () -> Unit = {}, aoRetirar: () -> Unit) {
    Column(Modifier.fillMaxWidth().padding(horizontal = Espaco.md, vertical = Espaco.sm), verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(linha.simbolo, style = estilo(Tipo.linha), color = Paleta.tinta)
            Spacer(Modifier.weight(1f).width(Espaco.sm))
            Text(linha.valor, style = estilo(Tipo.nota), color = Paleta.tinta)
        }
        Text("${linha.contrato} · ${linha.enderecoCurto}", style = estilo(Tipo.nota), color = Paleta.tintaSuave)
        // Retirar esta impede uma ordem aberta de executar, e nenhum livro avisa (o mesmo texto do iOS).
        linha.aviso?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.cautela) }
        val acao = linha.acao
        if (podeRetirar && acao != null) {
            BotaoSecundario(acao, Modifier.fillMaxWidth().padding(top = Espaco.xxs), sobreCartao = true) {
                Navegacao.cobrir { RevisaoDaRetirada(linha.id, aoSair = aoRetirar) }
            }
        }
        // A2: sem as ordens de agora desta rede, a de livro fica sem Reduzir e sem Retirar ate ler de novo.
        val naoLidas = linha.ordensNaoLidas
        if (podeRetirar && naoLidas != null) {
            Text(naoLidas, style = estilo(Tipo.nota), color = Paleta.cautela)
            BotaoSecundario(t("Tentar de novo"), Modifier.fillMaxWidth().padding(top = Espaco.xxs), sobreCartao = true, acao = aoLerDeNovo)
        }
    }
}

/** Retirar uma autorizacao: a revisao, a assinatura e o envio da troca, com `approve(spender, 0)`. */
@Composable
fun RevisaoDaRetirada(id: String, aoSair: () -> Unit = {}) {
    val controle = remember { ControleDaTroca("retirada") }
    RevisaoDaTroca(controle, encerra = true, aoSair = aoSair) { it.trabalhar("troca.retirar", JSONObject().put("id", id)) }
}

/** M4 (08/12/2026, como no iOS): a ordem nova de uma edicao ou renovacao cujo cancelamento a rede provou, direto na etapa 2. */
@Composable
fun RevisaoDaTrocaRetomada(id: String, aoSair: () -> Unit = {}) {
    val controle = remember { ControleDaTroca("retomada") }
    RevisaoDaTroca(controle, encerra = true, aoSair = aoSair) { it.trabalhar("troca.retomar", JSONObject().put("id", id)) }
}

/** F3b: a troca falhou e a autorizacao exata do plano ficou valendo. Retirar e uma transacao a mais, por escolha. */
@Composable
fun CartaoDaAutorizacaoQueFicou(linha: LinhaDaAutorizacao, aoAbrir: () -> Unit = {}) {
    Cartao(Modifier.fillMaxWidth().padding(top = Espaco.lg)) {
        // C3 (como no iOS): a reducao do USDT em duas transacoes deixou as ordens abertas sem autorizacao.
        Text(if (linha.restaura) t("As ordens abertas ficaram sem autorização.") else t("A autorização ficou valendo. Retirar?"),
             style = estilo(Tipo.linha), color = Paleta.tinta)
        // Com ordem ainda aberta no livro, a reducao ao que ela usa (item 4, como no iOS); sem nenhuma, a retirada.
        val manter = linha.manter
        Text(if (linha.restaura && manter != null) t("As ordens abertas usam %@, e %@ só pode gastar %@. Autorizar custa a taxa de uma transação.", manter, linha.contrato, linha.valor)
             else if (manter == null) t("%@ ainda pode gastar %@. Retirar custa a taxa de uma transação.", linha.contrato, linha.valor)
             else t("%@ ainda pode gastar %@. As ordens abertas usam %@: a autorização fica nesse valor. Custa a taxa de uma transação.", linha.contrato, linha.valor, manter),
             style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.xs))
        BotaoSecundario(linha.acao ?: t("Retirar"), Modifier.fillMaxWidth().padding(top = Espaco.sm), sobreCartao = true) {
            aoAbrir()
            Navegacao.cobrir { RevisaoDaRetirada(linha.id) }
        }
    }
}
