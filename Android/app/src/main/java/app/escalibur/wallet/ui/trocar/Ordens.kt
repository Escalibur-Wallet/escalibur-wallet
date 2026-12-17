package app.escalibur.wallet.ui.trocar

import androidx.compose.foundation.layout.height
import androidx.compose.foundation.shape.CircleShape
import app.escalibur.wallet.ui.comp.Interruptor
import app.escalibur.wallet.ui.comp.Girando
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.runtime.rememberCoroutineScope
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.ui.Ciclo
import app.escalibur.wallet.ui.comp.BotaoPrimario
import app.escalibur.wallet.ui.receber.opcional
import kotlinx.coroutines.launch
import android.icu.text.MeasureFormat
import android.icu.util.Measure
import android.icu.util.MeasureUnit
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import app.escalibur.wallet.ui.App
import app.escalibur.wallet.ui.Formato
import app.escalibur.wallet.ui.comp.BotaoSecundario
import app.escalibur.wallet.ui.comp.Cartao
import app.escalibur.wallet.ui.comp.BotaoTerciario
import app.escalibur.wallet.ui.comp.Confirmacao
import app.escalibur.wallet.ui.comp.AlertaDoIos
import app.escalibur.wallet.ui.comp.BotaoDeAlerta
import androidx.compose.ui.semantics.Role
import app.escalibur.wallet.ui.comp.LogoDaMoeda
import app.escalibur.wallet.ui.principal.Navegacao
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Altura
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Raio
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import kotlinx.coroutines.delay
import org.json.JSONArray
import org.json.JSONObject
import java.text.DateFormat
import java.util.Date

/**
 * As ordens limite abertas desta carteira em todas as redes com ordem limite, lidas da rede, ali
 * mesmo na tela da troca (auditoria 2, A3). A lista rele a cada 6 s enquanto esta na tela. Na troca
 * imediata (`soComOrdens`), a secao so aparece quando ha ordem.
 */
@Composable
fun OrdensAbertas(soComOrdens: Boolean, modifier: Modifier = Modifier) {
    val dono = LocalLifecycleOwner.current
    val carteira = App.estado.carteira?.id
    var visiveis by remember(carteira) { mutableIntStateOf(10) }
    var detalhe by remember { mutableStateOf<LinhaDaOrdem?>(null) }
    // A linha a cancelar: uma ordem, ou as gemeas (o popup pergunta quais).
    var cancelando by remember { mutableStateOf<LinhaDaOrdem?>(null) }
    var renovando by remember { mutableStateOf(false) }
    LaunchedEffect(carteira, ControleDasOrdens.pedido) {
        ControleDasOrdens.mostrar()
        dono.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            var inicial = true
            while (true) {
                ControleDasOrdens.ler(inicial)
                inicial = false
                delay(6_000)
            }
        }
    }
    val o = ControleDasOrdens.retrato
    val temLinhas = o != null && (o.ordens.isNotEmpty() || o.terminadas.isNotEmpty())
    // Bug hunt 1: sem linhas, a faixa "Criar agora" e os cartoes das que nao foram renovadas continuam a unica volta.
    if (soComOrdens && !temLinhas && o?.recriar == null && o?.soltas.isNullOrEmpty()) return
    Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text(if (o != null && o.ordens.isNotEmpty()) t("Ordens abertas (%lld)", o.ordens.size) else t("Ordens abertas"),
                 style = estilo(Tipo.cabecalho), color = Paleta.tinta, modifier = Modifier.weight(1f))
            if (o != null && o.podeAssinar && o.renovaveis.isNotEmpty()) {
                Text(t("Renovar todas"), style = estilo(Tipo.acao), color = Paleta.tinta,
                     modifier = Modifier.clickable(role = Role.Button) { renovando = true }.padding(vertical = Espaco.xs))
            }
        }
        // "Renovar todas" (16/12/2026, nota 4 do Kit): a faixa fixa das ordens canceladas esperando ser recriadas, relida com a
        // lista (de 6 em 6 s).
        FaixaDeRecriar(o?.recriar)
        // Item 10 da API do Kit: a troca que o lote tirou sem criar a nova fica dita aqui, com o motivo, ate o dono dispensar.
        val escopoDaSolta = rememberCoroutineScope()
        // api-kit 23, M4: sob "N ordens não foram renovadas"; cada uma com o motivo e "Dispensar". Build 27 (17/12/2026, como no
        // iOS): e "Criar de novo" quando o nucleo conhece as duas moedas: a ordem limite preenchida, na tela propria; nada e
        // criado sem a revisao de sempre, e a linha sai quando a ordem nova sair.
        val quantasSoltas = o?.soltas?.size ?: 0
        if (quantasSoltas > 0) Text(t("%lld ordens não foram renovadas", quantasSoltas), style = estilo(Tipo.cabecalho), color = Paleta.tinta)
        o?.soltas?.forEach { solta ->
            Cartao(Modifier.fillMaxWidth()) {
                Text(t("A ordem nova não foi criada"), style = estilo(Tipo.linha), color = Paleta.tinta)
                // Build 28, A3: as logos e o simbolo das moedas, como a linha da lista de ordens abertas (o token fora da lista tambem).
                Row(Modifier.padding(top = Espaco.xxs), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                    val vende = solta.optJSONObject("vende")?.let(::AtivoDaTroca)
                    val compra = solta.optJSONObject("compra")?.let(::AtivoDaTroca)
                    if (vende != null) LogosDoPar(vende, compra, vende.rede, vende.redeCoingecko)
                    Text(solta.optString("titulo"), style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.weight(1f))
                }
                Text(solta.optString("motivo"), style = estilo(Tipo.nota), color = Paleta.cautela, modifier = Modifier.padding(top = Espaco.xxs))
                // FIX 4 do Kit (como no iOS): sem a antiga sabidamente fechada, a nota de conferir, e so "Dispensar".
                solta.opcional("confira")?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.xxs)) }
                if (o?.podeAssinar == true && solta.optBoolean("criarDeNovo")) {
                    BotaoSecundario(t("Criar de novo"), Modifier.fillMaxWidth().padding(top = Espaco.sm), sobreCartao = true) {
                        val id = solta.optString("id")
                        Navegacao.cobrir { TelaDeCriarDeNovo(id) }
                    }
                }
                BotaoSecundario(t("Dispensar"), Modifier.fillMaxWidth().padding(top = Espaco.sm), sobreCartao = true) {
                    escopoDaSolta.launch {
                        runCatching { Api.objeto("ordens.dispensarSolta", JSONObject().put("id", solta.optString("id"))) }
                        ControleDasOrdens.reler()
                    }
                }
            }
        }
        // Build 28, A2: com mais de uma, dispensar todas de uma vez (as que a tela mostra).
        if (quantasSoltas > 1) {
            BotaoTerciario(t("Dispensar todas"), Modifier.fillMaxWidth()) {
                val ids = JSONArray((o?.soltas ?: emptyList()).map { it.optString("id") })
                escopoDaSolta.launch {
                    runCatching { Api.objeto("ordens.dispensarSoltas", JSONObject().put("ids", ids)) }
                    ControleDasOrdens.reler()
                }
            }
        }
        when {
            o == null || o.carregando -> Row(Modifier.heightIn(min = 44.dp), verticalAlignment = Alignment.CenterVertically,
                                             horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                Girando(Paleta.tintaSuave, 16.dp)
                Text(t("Lendo as ordens na rede."), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
            }
            o.falha != null && o.ordens.isEmpty() -> Column {
                Text(o.falha, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                BotaoTerciario(t("Tentar de novo")) { ControleDasOrdens.reler() }
            }
            !temLinhas -> {
                Text(t("Nenhuma ordem aberta. A que você criar, em qualquer rede, aparece aqui até executar, vencer ou você cancelar."),
                     style = estilo(Tipo.nota), color = Paleta.tintaApagada)
                o.semResposta?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaApagada) }
            }
            else -> {
                Column {
                    for (ordem in o.ordens.take(visiveis)) {
                        LinhaDaOrdemAberta(ordem) { detalhe = ordem }
                        // A recusada pela CoW: a outra saida, ao lado do cancelar na cadeia (que fica na folha), como no iOS.
                        ordem.retirarAutorizacao?.let { autorizacao ->
                            BotaoSecundario(t("Retirar autorização"), Modifier.padding(bottom = Espaco.xs)) {
                                Navegacao.cobrir { RevisaoDaRetirada(autorizacao.id) { ControleDasOrdens.reler() } }
                            }
                        }
                    }
                    for (terminada in o.terminadas) LinhaDaTerminada(terminada)
                }
                // De 10 em 10.
                if (o.ordens.size > visiveis) {
                    BotaoSecundario(t("Carregar mais (%lld)", minOf(10, o.ordens.size - visiveis)), Modifier.padding(top = Espaco.xs)) { visiveis += 10 }
                }
                o.semResposta?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaApagada) }
                if (o.ordens.isNotEmpty()) {
                    Text(if (o.podeAssinar) t("Toque numa ordem para ver os detalhes, mudar ou cancelar.")
                         else t("Esta carteira só acompanha: para cancelar, abra a carteira que assina."),
                         style = estilo(Tipo.nota), color = Paleta.tintaApagada)
                }
            }
        }
        // Build 28, A4 (item 4 de 08/12/2026): a autorizacao ao livro acima das ordens abertas, numa linha discreta no fim da
        // secao, "Autorizações acima das suas ordens: SHIB (1inch, CoW)". O toque abre a folha com a reducao ou a remocao de cada.
        // O nucleo so a manda com nada em curso naquele token e livro.
        o?.sobras?.takeIf { it.isNotEmpty() }?.let { sobras -> LinhaDasSobras(sobras) }
    }
    // A ordem so da 1inch: a folha pergunta se a CoW negocia o par, e o "Criar também na CoW" aparece quando a resposta chega.
    LaunchedEffect(detalhe?.id) {
        val aberta = detalhe?.takeIf { it.consultarGemea } ?: return@LaunchedEffect
        val nova = runCatching { LinhaDaOrdem(Api.objeto("ordens.gemea", JSONObject().put("ordem", aberta.id))) }.getOrNull()
        if (nova != null && detalhe?.id == nova.id) detalhe = nova
    }
    detalhe?.let { ordem ->
        FolhaDaOrdem(ordem, o?.podeAssinar == true, aoFechar = { detalhe = null }, aoEditar = {
            Navegacao.cobrir { TelaDeEditarOrdem(ordem.id) }
        }, aoCancelar = { cancelando = ordem }, aoCriarGemea = {
            Navegacao.cobrir { RevisaoDaGemea(ordem.id) }
        })
    }
    // Renovar todas: onde, como no iOS. Em lote (pedido do dono, 14/12/2026): um cancelamento por livro, a espera, e as novas
    // todas de uma vez, na tela do lote (RenovarTodas.kt). O Android nao tem a Escalibur Cold: sempre o lote.
    if (renovando && o != null) {
        val comecar = { livro: String -> renovando = false; RenovarTodas.comecar(livro) }
        AlertaDoIos(
            t("Renovar todas as ordens"),
            // A espera, dita antes de comecar (revisao de 08/12/2026, como no iOS): com os minutos das redes das ordens.
            (if (o.renovarComLivro) t("Primeiro, um cancelamento por livro: as da CoW numa assinatura só, sem taxa, e as da 1inch numa transação só, com a taxa da rede. Depois de a rede provar que nenhuma executou, as novas são criadas todas de uma vez, com o mesmo preço e prazo novo de 30 dias (ou o prazo da ordem que fica no outro livro). Se escolher Nas duas, cada ordem vira duas ordens separadas, uma na CoW e outra na 1inch, e as duas podem executar: você venderia o dobro.")
            else t("Primeiro, as ordens da CoW são canceladas numa assinatura só, sem taxa. Depois de a rede provar que nenhuma executou, as novas são criadas todas de uma vez, com o mesmo preço e prazo novo de 30 dias."))
                + (o.esperaDeRenovar?.let { "\n\n" + it } ?: ""),
            cancelar = BotaoDeAlerta(t("Agora não")) { renovando = false },
            acoes = if (o.renovarComLivro) listOf(
                BotaoDeAlerta(t("Só na CoW")) { comecar("cow") },
                BotaoDeAlerta(t("Só na 1inch")) { comecar("oneInch") },
                BotaoDeAlerta(t("Nas duas")) { comecar("both") },
            ) else listOf(BotaoDeAlerta(t("Renovar na CoW")) { comecar("cow") }),
            aoFechar = { renovando = false },
        )
    }
    // O cancelamento pergunta num popup, no meio da tela. Nas gemeas, quais: as duas (a da 1inch primeiro), ou so uma.
    cancelando?.let { ordem ->
        val gemea = ordem.gemea
        if (gemea == null) Confirmacao(
            t("Cancelar esta ordem?"), ordem.explicacao, t("Cancelar a ordem"),
            aoConfirmar = {
                cancelando = null
                FilaDeRenovacao.cancelar(listOf(ordem.id))
            },
            aoCancelar = { cancelando = null }, tituloDoCancelar = t("Manter a ordem"),
        ) else AlertaDoIos(
            t("Cancelar esta ordem?"), ordem.explicacao,
            cancelar = BotaoDeAlerta(t("Manter a ordem")) { cancelando = null },
            acoes = listOf(
                BotaoDeAlerta(t("Cancelar as duas"), cor = Paleta.baixa) { cancelando = null; FilaDeRenovacao.cancelar(listOf(gemea, ordem.id)) },
                BotaoDeAlerta(t("Cancelar só a da CoW")) { cancelando = null; FilaDeRenovacao.cancelar(listOf(ordem.id)) },
                BotaoDeAlerta(t("Cancelar só a da 1inch")) { cancelando = null; FilaDeRenovacao.cancelar(listOf(gemea)) },
            ),
            aoFechar = { cancelando = null },
        )
    }
}

/**
 * A revisao do cancelamento de uma ordem: a mesma revisao, PIN e assinatura de qualquer plano. `naFila`: parte do
 * "Cancelar as duas" ou do "Renovar todas": o envio chama a proxima revisao, e fechar sem enviar para as que faltam.
 */
@Composable
fun RevisaoDoCancelamento(ordem: String, naFila: Boolean = false) {
    val controle = remember { ControleDaTroca("cancelamento") }
    var saiu by remember { mutableStateOf(false) }
    if (naFila) DisposableEffect(Unit) { onDispose { if (!saiu) FilaDeRenovacao.parar() } }
    RevisaoDaTroca(controle, encerra = true, aoSair = {
        saiu = true
        if (naFila) FilaDeRenovacao.proxima()
    }) { it.trabalhar("troca.cancelar", JSONObject().put("ordem", ordem)) }
}

/**
 * "Criar também na 1inch" / "Criar também na CoW" (14/12/2026): a revisao de sempre da ordem limite, direto, com a gemea no
 * outro livro (a mesma venda, o mesmo minimo e o mesmo prazo), e o aceite da ordem nas duas. Sem pedido possivel (a ordem
 * mudou desde a leitura), a tela fecha e a lista rele.
 */
@Composable
fun RevisaoDaGemea(ordem: String) {
    val controle = remember { ControleDaTroca("gemea") }
    OuvirEventos(controle)
    RevisaoDaTroca(controle, encerra = true) {
        if (!it.trabalhar("troca.gemea", JSONObject().put("ordem", ordem))) ControleDasOrdens.reler()
    }
}

@Composable
private fun LinhaDaOrdemAberta(ordem: LinhaDaOrdem, acao: () -> Unit) {
    Row(
        Modifier.fillMaxWidth().heightIn(min = Altura.linha).clickable(onClick = acao).padding(vertical = Espaco.xxs),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
    ) {
        // As duas logos (16/12/2026): a mesma linha das listas do "Renovar todas".
        LogosDoPar(ordem.vende, ordem.compra, ordem.rede, ordem.redeCoingecko)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(ordem.titulo, style = estilo(Tipo.linha), color = Paleta.tinta)
            Text(ordem.detalhe, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
            ordem.preco?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave, maxLines = 1) }
            if (ordem.fracao != null) Text(vencimento(ordem.vence), style = estilo(Tipo.nota), color = Paleta.tintaApagada)
            if (ordem.semConfirmacao) Text(ordem.etiquetaDaGuardada ?: t("Sem confirmação da CoW"), style = estilo(Tipo.nota), color = Paleta.cautela)
            ordem.notaDoLivro?.let { Text(it, style = estilo(Tipo.nota), color = if (ordem.perdeuParaIrma) Paleta.cautela else Paleta.tintaApagada) }
        }
        val fracao = ordem.fracao
        if (fracao != null) AnelDoPreenchimento(fracao, 44.dp)
        else Text(vencimento(ordem.vence), style = estilo(Tipo.nota), color = Paleta.tintaSuave, textAlign = TextAlign.End)
    }
}

/**
 * A linha da ordem dentro do Enviar (o `LockedOrdersSheet` do iOS): como em Ordens abertas, com o cancelar na ponta. Com o
 * cancelamento enviado, o aviso de que a rede ainda confirma: ate la a ordem ainda pode executar.
 */
@Composable
fun LinhaDaOrdemQueCancela(ordem: LinhaDaOrdem, cancelando: Boolean, aoCancelar: () -> Unit) {
    Row(
        Modifier.fillMaxWidth().heightIn(min = Altura.linha).padding(vertical = Espaco.xxs),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
    ) {
        LogoDaOrdem(ordem.vende, ordem.rede, ordem.redeCoingecko)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(ordem.titulo, style = estilo(Tipo.linha), color = Paleta.tinta)
            Text(ordem.detalhe, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
            ordem.preco?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave, maxLines = 1) }
            if (cancelando) Text(t("Cancelamento enviado. Esperando a rede confirmar."), style = estilo(Tipo.nota), color = Paleta.cautela)
            else Text(vencimento(ordem.vence), style = estilo(Tipo.nota), color = Paleta.tintaApagada)
        }
        when {
            cancelando -> Girando(Paleta.tintaSuave, 18.dp)
            ordem.podeCancelar -> Box(
                Modifier.height(34.dp).clip(CircleShape).background(Paleta.trilho).clickable(onClick = aoCancelar).padding(horizontal = Espaco.sm),
                contentAlignment = Alignment.Center,
            ) { Text(t("Cancelar"), style = estilo(Tipo.rotulo), color = Paleta.baixa) }
        }
    }
}

@Composable
private fun LinhaDaTerminada(item: OrdemTerminada) {
    Row(
        Modifier.fillMaxWidth().heightIn(min = Altura.linha).padding(vertical = Espaco.xxs),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
    ) {
        LogoDaOrdem(item.vende, item.vende?.rede, item.vende?.redeCoingecko)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(item.titulo, style = estilo(Tipo.linha), color = Paleta.tinta)
            Text(item.resultado, style = estilo(Tipo.nota), color = if (item.executada) Paleta.alta else Paleta.tintaSuave)
        }
        AnelDoPreenchimento(item.fracao, 44.dp)
    }
}

@Composable
private fun LogoDaOrdem(ativo: AtivoDaTroca?, rede: String?, redeCoingecko: String?) {
    LogoDaMoeda(ativo?.coingecko, ativo?.simbolo ?: "?", 36.dp, rede = rede, redeCoingecko = redeCoingecko, naoConferido = ativo?.conferido != true)
}

/**
 * A folha da ordem: o que ela vende e recebe, o preco, o andamento, quando foi criada e quando vence, onde esta, mudar e cancelar.
 * Na altura do conteudo (`ajustada`), como no iOS: tudo a vista, ate o ultimo botao, sem rolar.
 */
@Composable
private fun FolhaDaOrdem(ordem: LinhaDaOrdem, podeAssinar: Boolean, aoFechar: () -> Unit, aoEditar: () -> Unit, aoCancelar: () -> Unit,
                         aoCriarGemea: () -> Unit) {
    Folha(t("Ordem limite"), aoFechar, ajustada = true) { fechar ->
        Column(Modifier.fillMaxWidth().padding(horizontal = Espaco.margem).padding(bottom = Espaco.md)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                LogoDaOrdem(ordem.vende, ordem.rede, ordem.redeCoingecko)
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Text(ordem.tituloCurto, style = estilo(Tipo.linha), color = Paleta.tinta)
                    Text(ordem.porNoMinimo, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                }
                ordem.fracao?.let { AnelDoPreenchimento(it, 44.dp) }
            }
            Column(Modifier.padding(top = Espaco.md).fillMaxWidth().clip(RoundedCornerShape(Raio.cartao)).background(Paleta.trilho)
                       .padding(horizontal = Espaco.md, vertical = Espaco.xs)) {
                ordem.precoCurto?.let { LinhaDoDetalhe(t("Preço"), it) }
                if (ordem.recebido != null) {
                    LinhaDoDetalhe(t("Já recebido"), ordem.recebido)
                    ordem.falta?.let { LinhaDoDetalhe(t("Falta vender"), it) }
                }
                ordem.criada?.let {
                    LinhaDoDetalhe(t("Criada em"), DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT, Formato.locale).format(Date(it)))
                }
                LinhaDoDetalhe(t("Vence"), vencimento(ordem.vence))
                ordem.refazer?.let { LinhaDoDetalhe(t("Refazer quando vencer"), if (it) t("Sim, com o mesmo preço") else t("Não")) }
                LinhaDoDetalhe(t("Rede"), ordem.redeNome)
                LinhaDoOnde(ordem.onde)
                ordem.notaDoLivro?.let { LinhaDoDetalhe(t("Junto"), it) }
            }
            // As gemeas: o risco de vender o dobro, aqui e nao na linha da lista (como no iOS).
            ordem.notaDoPar?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaApagada, modifier = Modifier.padding(top = Espaco.sm)) }
            // Pentest de 15/12/2026, N1: numa troca em curso, sem Editar, Renovar e Cancelar ate ela terminar (como no iOS).
            ordem.notaDaTroca?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.cautela, modifier = Modifier.padding(top = Espaco.sm)) }
            // Nas gemeas, o que o cancelar faz fica na pergunta do "Cancelar a ordem", e a espera da edicao, na revisao dela.
            when {
                !podeAssinar -> t("Esta carteira só acompanha: para mudar ou cancelar, abra a carteira que assina.")
                ordem.semConfirmacao -> ordem.notaDaGuardada ?: t("A CoW disse que recusou esta ordem, ou não respondeu com certeza. A ordem assinada vale até vencer, e só o cancelamento na cadeia garante que ela não executa.")
                ordem.gemea != null -> null
                ordem.podeEditar && ordem.notaDoEditar == null -> t("Uma ordem assinada não muda. Editar abre esta ordem com os valores dela; na revisão, ela é cancelada e a nova é criada, nesta ordem.")
                else -> ordem.explicacao
            }?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaApagada, modifier = Modifier.padding(top = Espaco.sm)) }
            // A da 1inch e as gemeas: o Editar muda so o "Refazer quando vencer", e a folha diz isso (como no iOS).
            if (podeAssinar && !ordem.semConfirmacao && ordem.podeEditar) {
                ordem.notaDoEditar?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaApagada, modifier = Modifier.padding(top = Espaco.sm)) }
            }
            // A recusada pela CoW: retirar a autorizacao, ao lado do cancelar na cadeia (como no iOS).
            ordem.retirarAutorizacao?.let { autorizacao ->
                BotaoSecundario(t("Retirar autorização"), Modifier.padding(top = Espaco.md)) {
                    fechar { Navegacao.cobrir { RevisaoDaRetirada(autorizacao.id) { ControleDasOrdens.reler() } } }
                }
            }
            // A gemea no outro livro (14/12/2026): a revisao de sempre da ordem limite, com a mesma venda, minimo e prazo.
            val gemea = ordem.criarGemea?.takeIf { podeAssinar }
            gemea?.let { BotaoSecundario(it, Modifier.padding(top = Espaco.md)) { fechar(aoCriarGemea) } }
            if (ordem.podeCancelar) {
                // A guardada so cancela: editar criaria outra ordem pela mesma CoW que nao confirmou esta.
                if (ordem.podeEditar) BotaoSecundario(t("Editar a ordem"), Modifier.padding(top = if (gemea != null) Espaco.sm else Espaco.md)) { fechar(aoEditar) }
                // A vencida pela irma continua assinada e ainda pode vender: cancelar e a acao principal (pentest de 29/11/2026).
                if (ordem.cancelarAgora) BotaoPrimario(t("Cancelar a ordem"), Modifier.padding(top = Espaco.md)) { fechar(aoCancelar) }
                else BotaoTerciario(
                    t("Cancelar a ordem"), Modifier.fillMaxWidth().padding(top = if (ordem.podeEditar || gemea != null) 0.dp else Espaco.md), cor = Paleta.baixa,
                ) { fechar(aoCancelar) }
            }
        }
    }
}

/** "Onde": os livros da linha separados por " · ", o sem saldo agora em cautela (como no iOS). */
@Composable
private fun LinhaDoOnde(livros: List<LivroDaOrdem>) {
    val valor = buildAnnotatedString {
        livros.forEachIndexed { indice, livro ->
            if (indice > 0) append(" · ")
            withStyle(SpanStyle(color = if (livro.semSaldo) Paleta.cautela else Paleta.tinta)) { append(livro.nome) }
        }
    }
    Row(Modifier.fillMaxWidth().heightIn(min = 40.dp).semantics(mergeDescendants = true) {}, verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
        Text(t("Onde"), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
        Spacer(Modifier.weight(1f))
        Text(valor, style = estilo(Tipo.nota), color = Paleta.tinta, textAlign = TextAlign.End)
    }
}

@Composable
private fun LinhaDoDetalhe(rotulo: String, valor: String) {
    Row(Modifier.fillMaxWidth().heightIn(min = 40.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
        Text(rotulo, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
        Spacer(Modifier.weight(1f))
        Text(valor, style = estilo(Tipo.nota), color = Paleta.tinta, textAlign = TextAlign.End)
    }
}

/** O anel do quanto ja foi preenchido, com o percentual no meio. */
@Composable
fun AnelDoPreenchimento(fracao: Double, tamanho: Dp) {
    Box(Modifier.size(tamanho), contentAlignment = Alignment.Center) {
        Canvas(Modifier.size(tamanho)) {
            val traco = 3.dp.toPx()
            drawCircle(Paleta.trilho, style = Stroke(traco), radius = size.minDimension / 2 - traco / 2)
            drawArc(if (fracao >= 1) Paleta.alta else Paleta.tinta, -90f, (360 * fracao.coerceIn(0.0, 1.0)).toFloat(), false,
                    topLeft = Offset(traco / 2, traco / 2), size = Size(size.width - traco, size.height - traco), style = Stroke(traco, cap = StrokeCap.Round))
        }
        Text(percentual(fracao), color = Paleta.tinta, fontSize = maxOf(10f, tamanho.value * 0.26f).sp, fontWeight = FontWeight.SemiBold)
    }
}

/** "37%": para baixo, nunca 0% com algo preenchido nem 100% sem estar inteira. */
fun percentual(fracao: Double): String = when {
    fracao <= 0 -> "0%"
    fracao >= 1 -> "100%"
    else -> (fracao * 100).toInt().let { if (it == 0) "<1%" else "${minOf(it, 99)}%" }
}

/**
 * "Vence em 6 d 23 h": o tempo que falta de verdade, nas duas maiores unidades, contando a cada
 * segundo. Sem prazo, "Até cancelar".
 */
@Composable
fun vencimento(vence: Long?): String {
    var agora by remember { mutableLongStateOf(System.currentTimeMillis()) }
    LaunchedEffect(vence) {
        while (vence != null) {
            delay(1_000)
            agora = System.currentTimeMillis()
        }
    }
    if (vence == null) return t("Até cancelar")
    val resta = (vence - agora) / 1000
    if (resta < 1) return t("Vencendo agora")
    val (grande, pequena) = when {
        resta >= 86_400 -> Measure(resta / 86_400, MeasureUnit.DAY) to Measure(resta % 86_400 / 3_600, MeasureUnit.HOUR)
        resta >= 3_600 -> Measure(resta / 3_600, MeasureUnit.HOUR) to Measure(resta % 3_600 / 60, MeasureUnit.MINUTE)
        else -> Measure(resta / 60, MeasureUnit.MINUTE) to Measure(resta % 60, MeasureUnit.SECOND)
    }
    val formato = MeasureFormat.getInstance(Formato.locale, MeasureFormat.FormatWidth.NARROW)
    val partes = listOf(grande, pequena).filter { it.number.toLong() > 0 }
    return t("Vence em %@", formato.formatMeasures(*partes.ifEmpty { listOf(pequena) }.toTypedArray()))
}

/**
 * A pergunta de refazer uma ordem limite vencida, por cima de qualquer aba, quando o app abre
 * destravado. Refazer abre a ordem pronta e a revisao de sempre; nada e assinado sem o dono.
 */
@Composable
fun PerguntaDasVencidas() {
    val escopo = rememberCoroutineScope()
    var pergunta by remember { mutableStateOf<JSONObject?>(null) }
    // M4 (08/12/2026, como no iOS): a troca de ordem cujo cancelamento a rede provou, e o aviso da que saiu.
    var troca by remember { mutableStateOf<JSONObject?>(null) }
    var avisoDaTroca by remember { mutableStateOf<String?>(null) }
    // "Renovar todas" em lote (pedido do dono, 14/12/2026, como no iOS): com mais de uma troca pronta, uma pergunta so.
    var lote by remember { mutableStateOf<JSONObject?>(null) }
    fun ler(resposta: JSONObject?) {
        pergunta = resposta?.optJSONObject("pergunta")
        troca = resposta?.optJSONObject("troca")
        avisoDaTroca = resposta?.opcional("avisoDaTroca")
        lote = resposta?.optJSONObject("lote")
    }
    var continuar by remember { mutableStateOf(true) }
    var decidiu by remember { mutableStateOf(false) }
    LaunchedEffect(App.estado.carteira?.id, Ciclo.vinda, FilaDeRenovacao.trocasConferidas) {
        // Depois da carteira aparecer: a folha por cima da tela que ainda carrega assustava.
        delay(900)
        val nova = runCatching { Api.objeto("ordens.vencidas") }.getOrNull()
        // Bug hunt 15: a releitura nunca troca a pergunta ou o aviso que o dono tem aberto; so as respostas dele (`trocar`).
        if (pergunta == null && troca == null && avisoDaTroca == null && lote == null) ler(nova)
    }
    fun trocar(metodo: String, id: String = "") {
        escopo.launch { ler(runCatching { Api.objeto(metodo, JSONObject().put("id", id)) }.getOrNull()) }
    }
    // Pentest de 15/12/2026, I4: com a tela do lote aberta, nenhuma pergunta por cima dela (as trocas sao dela agora).
    if (RenovarTodas.abertas > 0) return
    lote?.let { l ->
        val antigas = l.optJSONArray("antigas") ?: JSONArray()
        val ids = (0 until antigas.length()).map { antigas.optString(it) }
        // "Revisar as novas": a tela do lote, com tudo conferido de novo (a prova, o preco de agora, as taxas). Nota 3 do Kit
        // (16/12/2026): so o "Agora nao" explicito deixa para a proxima abertura. Aceitar NAO adia: a tela do lote toma as trocas,
        // e fechar sem criar as solta, e a pergunta volta. Fechar o aviso sem escolher so o tira desta vez.
        fun adiarTodas() {
            escopo.launch { ler(runCatching { Api.objeto("ordens.adiarTrocasDoLote", JSONObject().put("antigas", antigas)) }.getOrNull()) }
        }
        AlertaDoIos(
            l.optString("titulo"), l.optString("texto"),
            cancelar = BotaoDeAlerta(t("Agora não")) { lote = null; adiarTodas() },
            acoes = listOf(BotaoDeAlerta(t("Revisar as novas")) {
                lote = null
                RenovarTodas.retomar(ids)
            }),
            aoFechar = { lote = null },
        )
        return
    }
    troca?.let { tr ->
        val idDaTroca = tr.getString("id")
        Folha(tr.optString("titulo"), aoFechar = { if (decidiu) decidiu = false else trocar("ordens.adiarTroca", idDaTroca) }) { fechar ->
            Column(Modifier.fillMaxWidth().padding(horizontal = Espaco.margem).padding(bottom = Espaco.md)) {
                Text(tr.optString("texto"), style = estilo(Tipo.corpo), color = Paleta.tintaSuave)
                // M3 (como no iOS): abaixo de metade do mercado, nao cria por aqui; abaixo de 98%, o toque e o aceite explicito.
                if (!tr.optBoolean("bloqueia")) {
                    BotaoPrimario(if (tr.optBoolean("pedeAceite")) t("Criar mesmo assim") else t("Criar a ordem nova"), Modifier.padding(top = Espaco.lg)) {
                        decidiu = true
                        fechar {
                            troca = null
                            Navegacao.cobrir { RevisaoDaTrocaRetomada(idDaTroca) }
                        }
                    }
                }
                BotaoTerciario(t("Desistir"), Modifier.fillMaxWidth()) {
                    decidiu = true
                    fechar { trocar("ordens.desistirTroca", idDaTroca) }
                }
                BotaoTerciario(t("Agora não"), Modifier.fillMaxWidth()) {
                    decidiu = true
                    fechar { trocar("ordens.adiarTroca", idDaTroca) }
                }
            }
        }
        return
    }
    avisoDaTroca?.let { aviso ->
        Folha(t("A ordem nova não foi criada"), aoFechar = { trocar("ordens.vistoAvisoDaTroca") }) { fechar ->
            Column(Modifier.fillMaxWidth().padding(horizontal = Espaco.margem).padding(bottom = Espaco.md)) {
                Text(aviso, style = estilo(Tipo.corpo), color = Paleta.tintaSuave)
                BotaoPrimario(t("Entendi"), Modifier.padding(top = Espaco.lg)) { fechar { trocar("ordens.vistoAvisoDaTroca") } }
            }
        }
        return
    }
    val p = pergunta ?: return
    val id = p.getString("id")
    fun seguir(metodo: String) {
        escopo.launch { pergunta = runCatching { Api.objeto(metodo, JSONObject().put("ordem", id)).optJSONObject("pergunta") }.getOrNull() }
    }
    Folha(t("Uma ordem limite venceu"), aoFechar = {
        // O X e o deslizar: pergunta de novo so na proxima abertura.
        if (decidiu) decidiu = false else seguir("ordens.adiar")
    }) { fechar ->
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = Espaco.margem).padding(bottom = Espaco.md)) {
            val vende = p.optJSONObject("vende")?.let(::AtivoDaTroca)
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                LogoDaOrdem(vende, vende?.rede, vende?.redeCoingecko)
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Text(p.optString("titulo"), style = estilo(Tipo.linha), color = Paleta.tinta)
                    Text(p.optString("minimo"), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                }
            }
            Text(p.optString("texto"), style = estilo(Tipo.corpo), color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.md))
            p.opcional("parcial")?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.sm)) }
            p.opcional("abaixoDoMercado")?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.cautela, modifier = Modifier.padding(top = Espaco.sm)) }
            Row(Modifier.padding(top = Espaco.lg).fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text(t("Perguntar de novo quando vencer"), style = estilo(Tipo.linha), color = Paleta.tinta, modifier = Modifier.weight(1f))
                Interruptor(continuar, { continuar = it }, cor = Paleta.acento)
            }
            Text(t("Refazer pede a sua biometria ou o PIN: sem você, ninguém assina uma ordem nova com a sua chave."), style = estilo(Tipo.nota),
                 color = Paleta.tintaApagada, modifier = Modifier.padding(top = Espaco.xs))
            BotaoPrimario(t("Refazer a ordem"), Modifier.padding(top = Espaco.lg)) {
                decidiu = true
                val manter = continuar
                fechar {
                    pergunta = null
                    Navegacao.cobrir { TelaDeRefazerOrdem(id, manter) }
                }
            }
            BotaoTerciario(t("Não refazer"), Modifier.fillMaxWidth()) {
                decidiu = true
                fechar { seguir("ordens.naoRefazer") }
            }
            p.opcional("mais")?.let {
                Text(it, style = estilo(Tipo.nota), color = Paleta.tintaApagada, textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth())
            }
        }
    }
}

/**
 * Build 28, A4: a linha discreta das autorizacoes acima das ordens abertas, agrupada por token ("SHIB (1inch, CoW)"), que
 * abre a folha com o cartao de cada uma (reduzir ou remover, a revisao de sempre).
 */
@Composable
private fun LinhaDasSobras(sobras: List<LinhaDaAutorizacao>) {
    var aberta by remember { mutableStateOf(false) }
    val escopo = rememberCoroutineScope()
    val porToken = sobras.groupBy { it.simbolo ?: "" }.map { (simbolo, linhas) ->
        val livros = linhas.mapNotNull { it.livro }.distinct().sorted().joinToString(", ")
        if (simbolo.isEmpty()) livros else if (livros.isEmpty()) simbolo else "$simbolo ($livros)"
    }.filter { it.isNotEmpty() }
    Text(t("Autorizações acima das suas ordens: %@", porToken.joinToString("; ")), style = estilo(Tipo.nota), color = Paleta.tintaSuave,
         modifier = Modifier.fillMaxWidth().clickable(role = Role.Button) { aberta = true }.padding(vertical = Espaco.sm))
    if (aberta) {
        Folha(t("Autorizações acima das suas ordens"), aoFechar = { aberta = false }) { _ ->
            Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = Espaco.margem).padding(bottom = Espaco.md)) {
                for (sobra in sobras) {
                    CartaoDaAutorizacaoQueFicou(sobra) {
                        aberta = false
                        escopo.launch { runCatching { Api.objeto("ordens.esquecerSobra", JSONObject().put("id", sobra.id)) } }
                    }
                }
            }
        }
    }
}
