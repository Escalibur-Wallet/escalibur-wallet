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

/**
 * C3 (como no iOS): a reducao do USDT em duas transacoes deixou as ordens abertas sem autorizacao; Autorizar volta ao valor
 * EXATO delas. E o unico cartao de autorizacao que ficou: a oferta de retirar ou reduzir a que sobra acima das ordens (depois
 * de cancelar, de uma troca que falhou ou de uma ordem sair da lista) saiu do app (decisao do dono, 17/12/2026).
 */
@Composable
fun CartaoDaAutorizacaoQueFicou(linha: LinhaDaAutorizacao) {
    if (!linha.restaura) return
    Cartao(Modifier.fillMaxWidth().padding(top = Espaco.lg)) {
        Text(t("As ordens abertas ficaram sem autorização."), style = estilo(Tipo.linha), color = Paleta.tinta)
        linha.manter?.let { manter ->
            Text(t("As ordens abertas usam %@, e %@ só pode gastar %@. Autorizar custa a taxa de uma transação.", manter, linha.contrato, linha.valor),
                 style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.xs))
        }
        BotaoSecundario(linha.acao ?: t("Autorizar"), Modifier.fillMaxWidth().padding(top = Espaco.sm), sobreCartao = true) {
            Navegacao.cobrir { RevisaoDaRetirada(linha.id) }
        }
    }
}
