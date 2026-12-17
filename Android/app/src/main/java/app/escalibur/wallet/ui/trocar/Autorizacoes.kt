package app.escalibur.wallet.ui.trocar

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import app.escalibur.wallet.ui.comp.BotaoSecundario
import app.escalibur.wallet.ui.comp.Cartao
import app.escalibur.wallet.ui.principal.Navegacao
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import org.json.JSONObject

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
    RevisaoDaTroca(controle, encerra = true, aoSair = aoSair) {
        // Bug hunt 15: a troca que nao esta mais pronta (outra tela a levou, o lote abriu): diz e rele a pergunta, em vez de
        // fechar calada.
        if (!it.trabalhar("troca.retomar", JSONObject().put("id", id))) {
            app.escalibur.wallet.ui.comp.Avisos.mostrar(t("Esta ordem nova não está mais pronta para criar aqui. A lista de ordens foi lida de novo."),
                                                        app.escalibur.wallet.ui.comp.Avisos.Tipo.falha)
            FilaDeRenovacao.trocasConferidas += 1
            ControleDasOrdens.reler()
        }
    }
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
