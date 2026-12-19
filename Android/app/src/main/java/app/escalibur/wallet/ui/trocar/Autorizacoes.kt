package app.escalibur.wallet.ui.trocar

import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import app.escalibur.wallet.ui.t
import org.json.JSONObject

/** M4 (08/12/2026, como no iOS): a ordem nova de uma edicao ou renovacao cujo cancelamento a rede provou, direto na etapa 2. */
@Composable
fun RevisaoDaTrocaRetomada(id: String, aoSair: () -> Unit = {}) {
    val controle = remember { ControleDaTroca("retomada") }
    // Item 3 de 18/12/2026 (como a revisao da gemea e a tela da ordem editada ou refeita): os retratos que o nucleo manda por
    // evento no meio do envio (os passos, o "Conferindo na rede...", o "enviando" que deixa a tela acesa). Sem isto, a tela so
    // via a resposta da assinatura. Os retratos vem numerados, e o mais velho fica de fora (`aplicar`): o da resposta e o do
    // evento nao se somam.
    OuvirEventos(controle)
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
