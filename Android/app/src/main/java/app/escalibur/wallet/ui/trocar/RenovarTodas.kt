package app.escalibur.wallet.ui.trocar

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.nucleo.Eventos
import app.escalibur.wallet.nucleo.FalhaDoNucleo
import app.escalibur.wallet.ui.Autorizacao
import app.escalibur.wallet.ui.Ciclo
import app.escalibur.wallet.ui.Formato
import app.escalibur.wallet.ui.comp.Aceite
import app.escalibur.wallet.ui.comp.Avisos
import app.escalibur.wallet.ui.comp.BotaoPrimario
import app.escalibur.wallet.ui.comp.BotaoSecundario
import app.escalibur.wallet.ui.comp.BotaoTerciario
import app.escalibur.wallet.ui.comp.CabecalhoDaFolha
import app.escalibur.wallet.ui.comp.Cartao
import app.escalibur.wallet.ui.comp.Girando
import app.escalibur.wallet.ui.comp.LinhasDeRotuloEValor
import app.escalibur.wallet.ui.comp.LogoDaMoeda
import app.escalibur.wallet.ui.comp.movimentoReduzido
import app.escalibur.wallet.ui.comp.relogio
import app.escalibur.wallet.ui.enviar.PedidoDePassphrase
import app.escalibur.wallet.ui.principal.Navegacao
import app.escalibur.wallet.ui.receber.opcional
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Altura
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import app.escalibur.wallet.vigias.Vigia
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.NonCancellable
import org.json.JSONArray
import org.json.JSONObject
import java.util.Date
import kotlin.math.PI
import kotlin.math.sin

/**
 * "Renovar todas" em lote na carteira quente (pedido do dono, 14/12/2026; todas as redes de uma vez desde 16/12/2026), o
 * `RenewAllFlow` do iOS: uma revisao do cancelamento de todas as redes e UMA confirmacao; o andamento de cada rede, que passa
 * sozinho a revisao das novas quando a rede prova os cancelamentos; UMA confirmacao para todas as novas (FIX 9b, 17/12/2026:
 * so acima de 200 numa rede a confirmacao seguinte abre sozinha, na mesma tela); e o resumo, em ordens. Quem decide tudo e o nucleo (`RenovacaoEmLote`, com o condutor do Kit): a tela so mostra o retrato dele e
 * devolve o toque do dono, com a credencial.
 */
object RenovarTodas {
    /** Pentest de 15/12/2026, I4: telas do lote abertas agora. A pergunta das vencidas e das trocas fica calada enquanto ha uma. */
    var abertas by mutableIntStateOf(0)
        private set

    internal fun abriu() { abertas += 1 }
    internal fun saiu() { abertas = (abertas - 1).coerceAtLeast(0) }

    /** Do "Renovar todas" da lista: `livros` e "cow", "oneInch" ou "both". */
    fun comecar(livros: String) {
        Navegacao.cobrir { TelaDoLote("ordens.renovarTodas.planejar", JSONObject().put("livros", livros)) }
    }

    /** Da pergunta "Criar as N ordens novas agora?" e da faixa da lista ("Criar agora"): as trocas pendentes, pelo id da antiga. */
    fun retomar(antigas: List<String>) {
        Navegacao.cobrir { TelaDoLote("ordens.renovarTodas.retomar", JSONObject().put("antigas", JSONArray(antigas))) }
    }

    /** So no build de depuracao (`--es tela renovar-<etapa>`): cada tela do lote com ordens de exemplo, sem rede e sem chave. */
    fun demonstrar(etapa: String) {
        if (!app.escalibur.wallet.BuildConfig.DEBUG) return
        Navegacao.cobrir { TelaDoLote("ordens.renovarTodas.demo", JSONObject().put("etapa", etapa)) }
    }
}

@Composable
private fun TelaDoLote(metodo: String, corpo: JSONObject) {
    val escopo = rememberCoroutineScope()
    val contexto = LocalContext.current
    var r by remember { mutableStateOf<JSONObject?>(null) }
    // A chamada em curso daqui (a confirmacao com a credencial, um passo): os botoes esperam.
    var trabalhando by remember { mutableStateOf(false) }
    // O texto da recusa da credencial (PIN, passphrase), que o nucleo devolve como erro e nao no retrato.
    var recusa by remember { mutableStateOf<String?>(null) }
    var aceitePreco by remember { mutableStateOf(false) }
    var aceiteDuas by remember { mutableStateOf(false) }
    // Auditoria de 17/12/2026, L1 (como no iOS): a marca propria das antigas canceladas ha mais de 24 h.
    var aceiteAntigas by remember { mutableStateOf(false) }
    var saiu by remember { mutableStateOf(false) }
    // A tela ainda esta na pilha (o fechar que chega depois de ela sair nunca fecha outra tela).
    val viva = remember { java.util.concurrent.atomic.AtomicBoolean(true) }
    val pedirPermissao = app.escalibur.wallet.ui.avisos.rememberPermissaoDeNotificar()
    var avisando by remember { mutableStateOf(false) }
    // Bug hunt 13: o aviso so e prometido com a carteira que avisa E a permissao de notificar dada; relido depois do pedido.
    var permitido by remember { mutableStateOf(app.escalibur.wallet.vigias.Vigia.permitido(contexto)) }
    // Pentest de 15/12/2026, M2: o numero desta tela, dado ao abrir.
    val numero = remember { java.util.UUID.randomUUID().toString() }
    // h (17/12/2026): o id do lote desta tela, da primeira resposta da chamada dela.
    val loteDaTela = remember { java.util.concurrent.atomic.AtomicReference<String?>(null) }

    /** Auditoria F7: todo pedido leva o id deste lote; o nucleo recusa o de outra tela. */
    fun doLote(corpo: JSONObject = JSONObject()): JSONObject = corpo.also { j -> r?.optString("id")?.ifEmpty { null }?.let { j.put("id", it) } }

    /**
     * Revisao de 17/12/2026, h: o id do lote vem da primeira resposta da chamada DESTA tela (`primeira`), ou do primeiro evento
     * com o numero desta tela (`tela`, dado ao abrir: o andamento da chamada de abertura aparece); antes disso nenhum outro
     * retrato vale (o evento de outro lote chegava com `r` ainda vazio e tomava a tela), e depois so o deste id.
     */
    fun mostrar(novo: JSONObject?, primeira: Boolean = false) {
        if (novo == null) return
        val id = novo.optString("id")
        val meu = loteDaTela.get()
        if (meu == null) {
            if (!primeira && novo.optString("tela") != numero) return
            if (id.isNotEmpty()) loteDaTela.set(id)
        } else if (id != meu) return
        // Auditoria P4: um retrato mais velho (o evento que chegou depois da resposta do passo) nunca cobre o mais novo.
        val antes = r
        if (antes != null && antes.optString("id") == novo.optString("id") && novo.optInt("versao") < antes.optInt("versao")) return
        // A revisao nova (outro plano) pede as marcas de novo, como no iOS.
        val planoAntes = r?.optJSONObject("criacao")?.optString("plano")
        val planoAgora = novo.optJSONObject("criacao")?.optString("plano")
        if (planoAgora != planoAntes) { aceitePreco = false; aceiteDuas = false; aceiteAntigas = false }
        r = novo
    }

    /** Solta o lote no nucleo: o passo em curso termina (o envio nao para no meio), e so entao as trocas voltam a pergunta. */
    fun soltar() {
        val id = r?.optString("id") ?: ""
        CoroutineScope(Dispatchers.IO).launch {
            runCatching { Api.objeto("ordens.renovarTodas.fechar", JSONObject().put("id", id).put("tela", numero)) }
            FilaDeRenovacao.trocasConferidas += 1
        }
    }

    fun fechar() {
        if (saiu) return
        saiu = true
        soltar()
        ControleDasOrdens.reler()
        if (viva.get()) Navegacao.fechar()
    }

    /**
     * "Fechar e avisar depois" (auditoria F1, re-auditoria R1): a permissao primeiro; o nucleo para a leitura da prova e arma o
     * aviso persistente "Falta criar a ordem nova" das trocas pendentes desta rodada (vive alem do processo); so entao a tela
     * fecha.
     */
    fun fecharEAvisar() {
        if (saiu || avisando) return
        avisando = true
        val avisa = r?.optBoolean("avisa") == true
        val pedido = doLote()
        CoroutineScope(Dispatchers.Main).launch {
            // api-kit 23, L7: a permissao pedida antes de armar.
            if (avisa) runCatching { pedirPermissao() }
            permitido = app.escalibur.wallet.vigias.Vigia.permitido(contexto)
            val resposta = runCatching { Api.objeto("ordens.renovarTodas.avisarDepois", pedido) }.getOrNull()
            // Bug hunt 8: as trocas desta rodada saem da pergunta "Criar as N ordens novas agora?" desta abertura (a faixa e o
            // aviso seguem como a volta); sem isto, a lista perguntava na hora em que a tela fechava.
            resposta?.optJSONArray("antigas")?.takeIf { it.length() > 0 }?.let { antigas ->
                runCatching { Api.objeto("ordens.adiarTrocasDoLote", JSONObject().put("antigas", antigas)) }
            }
            fechar()
        }
    }
    DisposableEffect(Unit) {
        RenovarTodas.abriu()
        onDispose {
            viva.set(false)
            RenovarTodas.saiu()
            if (!saiu && !avisando) soltar()
        }
    }
    // Re-auditoria R1: o aviso ao ir para o fundo e armado no nucleo (`Sessao.foiParaSegundoPlano`), persistente.
    // M2: a tela viva da sinal de 30 em 30 s; sem sinal por 2 minutos, fora de um passo, o nucleo solta as trocas do lote.
    LaunchedEffect(Unit) {
        while (true) {
            delay(30_000)
            if (saiu) break
            runCatching { Api.objeto("ordens.renovarTodas.retrato", doLote()) }
        }
    }
    LaunchedEffect(Unit) {
        trabalhando = true
        try {
            mostrar(Api.objeto(metodo, JSONObject(corpo.toString()).put("tela", numero)), primeira = true)
        } catch (_: FalhaDoNucleo) {
            // Bug hunt 19: na retomada as antigas ja sairam: nunca "as ordens continuam como estavam".
            Avisos.mostrar(if (metodo == "ordens.renovarTodas.retomar")
                               t("Não foi possível abrir as ordens novas agora. As que faltam continuam no cartão da lista de ordens, para criar depois.")
                           else t("Nenhuma ordem pôde entrar no lote. As ordens continuam como estavam."), Avisos.Tipo.falha)
            fechar()
        } finally {
            trabalhando = false
        }
    }
    // O andamento (cancelamentos, prova, envio), que o nucleo avisa sem a tela perguntar.
    LaunchedEffect(Unit) {
        // Pentest de 15/12/2026, I4: so o retrato DESTE lote.
        Eventos.eventos.filter { it.nome == "renovarTodas" }.collect { evento ->
            runCatching {
                // h: so depois da primeira resposta desta tela, e so com o id dela (a conferencia fica no `mostrar`).
                mostrar(JSONObject(evento.json))
            }
        }
    }
    val etapa = r?.optString("etapa") ?: "montando"
    val ocupado = trabalhando || r?.optBoolean("ocupado") == true
    val podeFecharNoAndamento = etapa == "andamento" && r?.optJSONObject("andamento")?.optBoolean("podeFechar") == true
    // Nota 2 do Kit: a tela acesa enquanto um passo trabalha (montando, cancelando, provando, enviando); apagada em toda saida.
    val vista = LocalView.current
    val acesa = ocupado || etapa == "montando" || etapa == "andamento" || etapa == "enviando"
    DisposableEffect(acesa) {
        vista.keepScreenOn = acesa
        onDispose { vista.keepScreenOn = false }
    }
    // Enviando, assinando ou cancelando: a tela nao fecha (o voltar nao faz nada), como a revisao de uma ordem. Na leitura da
    // prova, o voltar e o "Fechar e avisar depois".
    val presa = !podeFecharNoAndamento && (ocupado || etapa == "enviando" || etapa == "andamento")
    BackHandler(enabled = true) {
        when {
            podeFecharNoAndamento -> fecharEAvisar()
            !presa -> fechar()
        }
    }

    /**
     * Auditoria P2: o lote fechou sem esta tela (parada por mais de 2 minutos, o app travado): diz isso e reabre das trocas
     * gravadas desta rodada, com tudo conferido de novo. Sem nenhuma (nada foi cancelado ainda), so fecha.
     */
    fun reabrir(ultimo: JSONObject?) {
        val antigas = ultimo?.optJSONArray("antigas")?.let { a -> (0 until a.length()).map { a.optString(it) } }.orEmpty()
        Avisos.mostrar(t("A tela do lote ficou parada e foi fechada. Nada foi assinado depois disso; confira de novo."), Avisos.Tipo.falha)
        fechar()
        if (antigas.isNotEmpty()) RenovarTodas.retomar(antigas)
    }

    /** A confirmacao: a passphrase antes (se a carteira tem), depois a biometria ou o PIN, para os planos que a tela mostra. */
    fun confirmar(metodoDaConfirmacao: String, extra: JSONObject, motivo: String, pedidoDaPassphrase: String?, naoSaiu: String) {
        val atual = r ?: return
        if (trabalhando) return
        escopo.launch {
            recusa = null
            // api-kit 24: a permissao de avisar e pedida no toque do cancelamento, antes do primeiro envio.
            if (metodoDaConfirmacao == "ordens.renovarTodas.cancelar" && atual.optBoolean("avisa")) {
                runCatching { pedirPermissao() }
                permitido = app.escalibur.wallet.vigias.Vigia.permitido(contexto)
            }
            if (atual.optBoolean("semConferencia")) {
                recusa = t("Esta versão do app não consegue conferir a passphrase desta carteira, e ela não assina aqui. As palavras com a passphrase continuam abrindo a carteira em qualquer carteira BIP-39.")
                return@launch
            }
            var passphrase: PedidoDePassphrase.Resposta? = null
            if (atual.optBoolean("pedePassphrase")) {
                passphrase = PedidoDePassphrase.pedir(atual.optString("nomeDaCarteira"), pedidoDaPassphrase, ofereceFolga = true) ?: return@launch
            }
            trabalhando = true
            try {
                // A passphrase vai ao nucleo antes do PIN, num buffer seguro dele, e a daqui sai zerada ja.
                passphrase?.let { Api.comSegredo("passphrase.entregar", JSONObject(), it.bytes) }
                if (passphrase != null && !Ciclo.primeiroPlano) return@launch
                Autorizacao.tentando(motivo) { credencial ->
                    val pedido = doLote(JSONObject(extra.toString())).put("credencial", credencial.json())
                    passphrase?.folga?.let { pedido.put("folga", it) }
                    // 17/12/2026 (Play 1016): a resposta e aplicada mesmo com a chamada cancelada no meio.
                    withContext(NonCancellable) { mostrar(Api.comSegredo(metodoDaConfirmacao, pedido, *credencial.partes())) }
                }
            } catch (falha: FalhaDoNucleo) {
                if (falha.codigo == "troca.semOrdem") { reabrir(atual); return@launch }
                mostrar(runCatching { Api.objeto("ordens.renovarTodas.retrato", doLote()) }.getOrNull())
                recusa = when (falha.codigo) {
                    "passphrase.errada" -> t("A passphrase não confere. Nada foi assinado. Escreva igual ao que você anotou: maiúscula, acento e espaço contam.")
                    "passphrase.espera" -> t("Muitas passphrases erradas. Tente de novo às %@.", Formato.relogio(Date(falha.dados.optDouble("ate", 0.0).toLong())))
                    "envio.pedePassphrase" -> t("A folga da passphrase acabou. Toque de novo para enviar.")
                    "envio.motor" -> falha.dados.optString("mensagem", "").ifEmpty { null } ?: naoSaiu
                    else -> Autorizacao.mensagemDeRecusa(falha) ?: naoSaiu
                }
            } finally {
                passphrase?.bytes?.fill(0)
                if (passphrase != null) runCatching { app.escalibur.wallet.nucleo.Nucleo.chamar("passphrase.descartar", "{}") }
                trabalhando = false
            }
        }
    }

    fun passo(metodoDoPasso: String, corpoDoPasso: JSONObject = JSONObject()) {
        if (trabalhando) return
        val antes = r
        escopo.launch {
            recusa = null
            trabalhando = true
            try {
                withContext(NonCancellable) { mostrar(Api.objeto(metodoDoPasso, doLote(corpoDoPasso))) }
            } catch (falha: FalhaDoNucleo) {
                // Bug hunt 19: so o lote que fechou sem esta tela reabre; outra falha diz o que foi e a tela fica.
                if (falha.codigo == "troca.semOrdem") reabrir(antes)
                else {
                    mostrar(runCatching { Api.objeto("ordens.renovarTodas.retrato", doLote()) }.getOrNull())
                    recusa = t("Não foi possível seguir agora. Nada novo foi assinado. Tente de novo.")
                }
            } finally {
                trabalhando = false
            }
        }
    }

    // Auditoria F5: a revisao das novas so conta como vista quando aparece aqui (o plano e a vez dela).
    val planoNaTela = if (etapa == "criar") r?.optJSONObject("criacao")?.optString("plano") else null
    val vezNaTela = r?.optJSONObject("criacao")?.optInt("vez") ?: -1
    LaunchedEffect(planoNaTela, vezNaTela) {
        val plano = planoNaTela ?: return@LaunchedEffect
        repeat(10) {
            val marcado = runCatching {
                Api.objeto("ordens.renovarTodas.mostrou", doLote(JSONObject().put("plano", plano).put("vez", vezNaTela))).optBoolean("marcado")
            }.getOrDefault(false)
            if (marcado) return@LaunchedEffect
            delay(500)
        }
    }

    val atual = r
    val moedas = atual?.optJSONArray("moedas")
    Column(Modifier.fillMaxSize().background(Paleta.vazio).statusBarsPadding().navigationBarsPadding()) {
        CabecalhoDaFolha(atual?.optString("titulo")?.ifEmpty { null } ?: t("Renovar todas"),
                         when { podeFecharNoAndamento -> ({ fecharEAvisar() }); presa -> null; else -> ({ fechar() }) })
        if (etapa == "montando") {
            // Nota 8 do Kit: o carregando no meio da tela, com as logos das moedas do lote.
            Box(Modifier.weight(1f).fillMaxWidth().padding(horizontal = Espaco.margem), contentAlignment = Alignment.Center) {
                Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(Espaco.lg)) {
                    LogosDoLote(moedas)
                    Text(atual?.opcional("texto") ?: t("Montando o lote…"), style = estilo(Tipo.corpo), color = Paleta.tintaSuave,
                         textAlign = TextAlign.Center)
                }
            }
        } else {
            Column(
                Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = Espaco.margem)
                    .padding(top = Espaco.md, bottom = Espaco.md),
                verticalArrangement = Arrangement.spacedBy(Espaco.lg),
            ) {
                when (etapa) {
                    "falhou" -> Text(atual?.opcional("texto") ?: "", style = estilo(Tipo.corpo), color = Paleta.tinta)
                    "cancelar" -> atual?.optJSONObject("cancelamento")?.let {
                        // FIX 9a: o aceite do risco alto e o "Ler de novo" de cada token montam a rodada de novo no nucleo.
                        RevisaoDoCancelamentoEmLote(it, ocupado,
                                                    aoAceitar = { chave, marcou -> passo("ordens.renovarTodas.aceitarLeitura", JSONObject().put("chave", chave).put("marcado", marcou)) },
                                                    aoLerDeNovo = { chave -> passo("ordens.renovarTodas.lerDeNovo", JSONObject().put("chave", chave)) })
                    }
                    "andamento" -> atual?.optJSONObject("andamento")?.let { AndamentoDoLote(it, moedas, avisa = atual.optBoolean("avisa") && permitido) }
                    "criar" -> atual?.optJSONObject("criacao")?.let { c ->
                        RevisaoDasNovas(c, aceitePreco, { aceitePreco = it }, aceiteDuas, { aceiteDuas = it }, aceiteAntigas, { aceiteAntigas = it },
                                        habilitado = !ocupado)
                    }
                    "enviando" -> atual?.optJSONObject("envio")?.let { EnvioDoLote(it) }
                    "resumo" -> atual?.optJSONObject("resumo")?.let { ResumoDoLote(it) }
                }
                // A nota do nucleo (os dados venceram, a fila da conta) e a da credencial.
                for (texto in listOfNotNull(atual?.opcional("nota"), recusa).distinct()) {
                    Text(texto, style = estilo(Tipo.nota), color = Paleta.cautela)
                }
            }
        }
        // O rodape: os botoes de cada etapa.
        Column(Modifier.fillMaxWidth().padding(horizontal = Espaco.margem).padding(top = Espaco.xs, bottom = Espaco.md),
               verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
            when (etapa) {
                "cancelar" -> {
                    val c = atual?.optJSONObject("cancelamento")
                    val ordens = c?.optInt("cancelar") ?: 0
                    val reenvio = c?.optBoolean("reenvio") == true
                    // api-kit 23, L1: o motivo da biometria com varias redes diz o total de ordens e de redes.
                    val redesDoCancelamento = c?.optJSONArray("redes")?.length() ?: 0
                    val nasDuasNoCancelamento = c?.optJSONArray("redes")?.let { a -> (0 until a.length()).sumOf { a.optJSONObject(it)?.optInt("nasDuas") ?: 0 } } ?: 0
                    // api-kit 24: N linhas, M delas nos dois livros, R redes; sem par nos dois livros, a frase curta.
                    val motivoDoCancelamento = when {
                        redesDoCancelamento <= 1 -> t("Cancelar as ordens")
                        nasDuasNoCancelamento > 0 -> t("Cancelar %lld ordens (%lld nos dois livros) em %lld redes", ordens, nasDuasNoCancelamento, redesDoCancelamento)
                        else -> t("Cancelar %lld ordens em %lld redes", ordens, redesDoCancelamento)
                    }
                    val tentarDeNovo = (c?.optJSONArray("naoSaiu")?.length() ?: 0) > 0
                    BotaoPrimario(when {
                                      reenvio -> t("Cancelar na CoW")
                                      tentarDeNovo -> t("Tentar de novo")
                                      else -> t("Cancelar as %lld ordens", ordens)
                                  }, ligado = ordens > 0, carregando = ocupado) {
                        val plano = c?.optString("plano") ?: return@BotaoPrimario
                        confirmar("ordens.renovarTodas.cancelar", JSONObject().put("plano", plano), motivoDoCancelamento,
                                  t("Para cancelar as ordens de %@, digite a passphrase. Depois vem a biometria ou o PIN, como sempre.",
                                    atual?.optString("nomeDaCarteira") ?: ""),
                                  t("O cancelamento não saiu. A ordem continua aberta."))
                    }
                    // F6 e api-kit 23, L3: segue para as novas ja liberadas; as que esperam a CoW ficam gravadas para depois.
                    if (reenvio) BotaoTerciario(t("Criar as prontas agora"), Modifier.fillMaxWidth()) { passo("ordens.renovarTodas.pularReenvio") }
                }
                "andamento" -> if (podeFecharNoAndamento) {
                    // Auditoria 4, item 6: a espera da montagem parada no teto: as linhas ficam guardadas, e este toque monta de novo.
                    if (atual?.optJSONObject("andamento")?.optString("fase") == "parada") {
                        BotaoSecundario(t("Conferir de novo"), ligado = !ocupado) { passo("ordens.renovarTodas.conferirDeNovo") }
                    }
                    // api-kit 23, L7: a carteira sem aviso do sistema (com passphrase) nao promete o aviso.
                    // Bug hunt 13: com a permissao negada, "Fechar" (o aviso nao sairia).
                    BotaoTerciario(if (atual?.optBoolean("avisa") == true && permitido) t("Fechar e avisar depois") else t("Fechar"), Modifier.fillMaxWidth()) { fecharEAvisar() }
                }
                "criar" -> {
                    val c = atual?.optJSONObject("criacao")
                    val novas = c?.optInt("novas") ?: 0
                    val precisaPreco = c?.opcional("aceitePreco") != null
                    val precisaDuas = c?.opcional("aceiteDuas") != null
                    val precisaAntigas = c?.opcional("aceiteAntigas") != null
                    BotaoPrimario(t("Criar as %lld ordens novas", novas),
                                  ligado = novas > 0 && (!precisaPreco || aceitePreco) && (!precisaDuas || aceiteDuas) && (!precisaAntigas || aceiteAntigas),
                                  carregando = ocupado) {
                        val plano = c?.optString("plano") ?: return@BotaoPrimario
                        // As marcas vao pelo id de cada linha abaixo do preco: o nucleo confere que todas estao aqui.
                        val aceites = if (precisaPreco && aceitePreco) c?.optJSONArray("abaixo") ?: JSONArray() else JSONArray()
                        val redesDaCriacao = c?.optJSONArray("redes")?.length() ?: 0
                        val nasDuas = c?.optJSONArray("redes")?.let { a -> (0 until a.length()).sumOf { a.optJSONObject(it)?.optInt("nasDuas") ?: 0 } } ?: 0
                        confirmar("ordens.renovarTodas.criar",
                                  JSONObject().put("plano", plano).put("aceites", aceites).put("duas", precisaDuas && aceiteDuas)
                                      .put("antigas", precisaAntigas && aceiteAntigas),
                                  when {
                                      redesDaCriacao <= 1 -> t("Criar as ordens novas")
                                      nasDuas > 0 -> t("Criar %lld ordens novas (%lld nos dois livros) em %lld redes", novas, nasDuas, redesDaCriacao)
                                      else -> t("Criar %lld ordens novas em %lld redes", novas, redesDaCriacao)
                                  },
                                  null, t("A ordem não saiu. Nada foi debitado."))
                    }
                }
                "enviando" -> BotaoPrimario(t("Enviando…"), ligado = false, carregando = true) {}
                "resumo" -> {
                    if (atual?.optJSONObject("resumo")?.optBoolean("podeTentarDeNovo") == true) {
                        BotaoSecundario(t("Tentar de novo"), ligado = !ocupado) { passo("ordens.renovarTodas.tentarDeNovo") }
                    }
                    BotaoPrimario(t("Concluir"), ligado = !ocupado) { fechar() }
                }
                "falhou" -> BotaoPrimario(t("Fechar")) { fechar() }
            }
        }
    }
}

// MARK: As pecas

/**
 * As logos das moedas do lote em laco suave (nota 8 do Kit): cada uma sobe e desce um pouco, uma depois da outra. Com o
 * movimento reduzido, paradas.
 */
@Composable
private fun LogosDoLote(moedas: JSONArray?, tamanho: androidx.compose.ui.unit.Dp = 44.dp) {
    val lista = (0 until (moedas?.length() ?: 0)).mapNotNull { moedas?.optJSONObject(it)?.let(::AtivoDaTroca) }.take(6)
    val parado = movimentoReduzido()
    val tempo by relogio(parado)
    if (lista.isEmpty()) {
        Girando(Paleta.tintaSuave, 22.dp)
        return
    }
    Row(horizontalArrangement = Arrangement.spacedBy((-10).dp), verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier.height(tamanho + 16.dp)) {
        lista.forEachIndexed { indice, ativo ->
            val fase = if (parado) 0f else sin((tempo * 2f * PI.toFloat() / 1.6f) - indice * 0.7f)
            LogoDaMoeda(ativo.coingecko, ativo.simbolo, tamanho, modifier = Modifier.offset(y = (fase * 6f).dp),
                        rede = ativo.rede, redeCoingecko = ativo.redeCoingecko, naoConferido = !ativo.conferido)
        }
    }
}

/** As duas logos da ordem: a vendida (com a rede) e, menor, a comprada no canto, como a linha da lista de ordens abertas. */
@Composable
internal fun LogosDoPar(vende: AtivoDaTroca?, compra: AtivoDaTroca?, rede: String?, redeCoingecko: String?) {
    Box(Modifier.width(if (compra != null) 46.dp else 36.dp).height(36.dp)) {
        LogoDaMoeda(vende?.coingecko, vende?.simbolo ?: "?", 36.dp, rede = rede, redeCoingecko = redeCoingecko,
                    naoConferido = vende?.conferido != true)
        if (compra != null) {
            LogoDaMoeda(compra.coingecko, compra.simbolo, 20.dp, modifier = Modifier.align(Alignment.TopEnd),
                        naoConferido = !compra.conferido)
        }
    }
}

/** Uma linha de ordem do lote: a mesma da lista de ordens abertas (`LinhaDaOrdemAberta`), as duas logos, os mesmos tamanhos. */
@Composable
private fun LinhaDoLote(l: JSONObject) {
    val vende = l.optJSONObject("vende")?.let(::AtivoDaTroca)
    val compra = l.optJSONObject("compra")?.let(::AtivoDaTroca)
    Row(
        Modifier.fillMaxWidth().heightIn(min = Altura.linha).padding(vertical = Espaco.xxs),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
    ) {
        LogosDoPar(vende, compra, l.optString("rede").ifEmpty { null }, l.optString("redeCoingecko").ifEmpty { null })
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(l.optString("titulo"), style = estilo(Tipo.linha), color = Paleta.tinta)
            l.opcional("detalhe")?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave) }
            l.opcional("preco")?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave, maxLines = 1) }
            l.opcional("nota")?.let {
                Text(it, style = estilo(Tipo.nota), color = if (l.optBoolean("cautela")) Paleta.cautela else Paleta.tintaApagada)
            }
            // Auditoria F4: o fim de verdade da ordem nova, com data e hora.
            if (l.has("valeAte") && !l.isNull("valeAte")) {
                val fim = Date(l.optDouble("valeAte").toLong())
                Text(t("Vale até %@", Formato.diaLongo(fim) + ", " + Formato.relogio(fim)), style = estilo(Tipo.nota), color = Paleta.tintaApagada)
            }
        }
        if (l.has("vence") && !l.isNull("vence")) {
            Text(vencimento(l.optDouble("vence").toLong()), style = estilo(Tipo.nota), color = Paleta.tintaSuave, textAlign = TextAlign.End)
        }
    }
}

/** Ate 5 linhas e "Ver todas (N)" (nota 7 do Kit). */
@Composable
private fun LinhasDoLote(linhas: JSONArray?, limite: Int = 5, chave: String = "") {
    val total = linhas?.length() ?: 0
    if (total == 0) return
    // Bug hunt 16: "Ver todas" fica aberto entre um retrato e o seguinte (a lista nova e outro JSONArray, a chave e a mesma).
    var todas by remember(chave) { mutableStateOf(false) }
    Column {
        for (i in 0 until if (todas) total else minOf(total, limite)) linhas?.optJSONObject(i)?.let { LinhaDoLote(it) }
        if (!todas && total > limite) {
            Text(t("Ver todas (%lld)", total), style = estilo(Tipo.acao), color = Paleta.tinta,
                 modifier = Modifier.clickable { todas = true }.padding(vertical = Espaco.sm))
        }
    }
}

@Composable
private fun TituloDaSecao(titulo: String, conta: String? = null) {
    Row(Modifier.fillMaxWidth().padding(top = Espaco.xs), verticalAlignment = Alignment.CenterVertically) {
        Text(titulo, style = estilo(Tipo.cabecalho), color = Paleta.tinta, modifier = Modifier.weight(1f))
        conta?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave) }
    }
}

private fun ordens(n: Int) = if (n == 1) t("1 ordem") else t("%lld ordens", n)

/** L5 (17/12/2026, como no iOS): "12 linhas (14 ordens)", ou so as linhas quando cada uma e uma ordem. */
private fun linhasEOrdens(linhas: Int, ordens: Int): String {
    val texto = if (linhas == 1) t("1 linha") else t("%lld linhas", linhas)
    return if (ordens == linhas || ordens == 0) texto else texto + " (" + ordens(ordens) + ")"
}

// MARK: As etapas

@Composable
private fun ColumnScope.RevisaoDoCancelamentoEmLote(c: JSONObject, ocupado: Boolean, aoAceitar: (String, Boolean) -> Unit,
                                                    aoLerDeNovo: (String) -> Unit) {
    if (c.optBoolean("reenvio")) {
        // Auditoria F6: a CoW nao recebeu (ou nao confirmou) o cancelamento destas: termina aqui, numa assinatura sem taxa.
        Text(t("Falta confirmar o cancelamento na CoW de %lld ordens", c.optInt("cancelar")), style = estilo(Tipo.cabecalho), color = Paleta.tinta)
        Text(t("A CoW não recebeu o cancelamento destas ordens, ou não respondeu. Uma assinatura, sem taxa, termina o cancelamento; depois a rede confirma e as novas aparecem para você conferir."),
             style = estilo(Tipo.corpo), color = Paleta.tintaSuave)
        val redes = c.optJSONArray("redes") ?: JSONArray()
        Cartao {
            LinhasDeRotuloEValor((0 until redes.length()).mapNotNull { redes.optJSONObject(it) }.map { it.optString("nome") to ordens(it.optInt("cancelar")) })
        }
        // Bug hunt 11: as ordens que esta assinatura cancela, linha a linha.
        for (i in 0 until redes.length()) {
            val rede = redes.optJSONObject(i) ?: continue
            LinhasDoLote(rede.optJSONArray("linhas"), chave = rede.optString("id") + "|reenvio")
        }
        return
    }
    // Build 28, A5: o envio anterior nao saiu em rede nenhuma: o motivo de cada rede no alto; nada foi cancelado.
    val naoSaiu = c.optJSONArray("naoSaiu") ?: JSONArray()
    if (naoSaiu.length() > 0) {
        Cartao {
            Text(t("Nada foi cancelado. As ordens continuam como estavam."), style = estilo(Tipo.linha), color = Paleta.cautela)
            for (i in 0 until naoSaiu.length()) {
                val rede = naoSaiu.optJSONObject(i) ?: continue
                Text(rede.optString("nome") + ": " + rede.optString("motivo"), style = estilo(Tipo.nota), color = Paleta.tintaSuave,
                     modifier = Modifier.padding(top = Espaco.xxs))
            }
        }
    }
    Text(t("As ordens antigas de todas as redes são canceladas numa confirmação só: as da CoW por assinatura, sem taxa; as da 1inch numa transação por rede, com a taxa da rede. Assim que a rede confirmar cada cancelamento, as novas aparecem para você conferir e criar."),
         style = estilo(Tipo.corpo), color = Paleta.tintaSuave)
    // As contas em ORDENS (nota 9 do Kit).
    Cartao {
        val linhas = mutableListOf(t("Cancelar") to ordens(c.optInt("cancelar")), t("Criar") to ordens(c.optInt("novas")))
        if (c.optInt("ficam") > 0) linhas += t("Ficam como estão") to ordens(c.optInt("ficam"))
        if (c.optInt("adotadas") > 0) linhas += t("Já canceladas, só falta criar") to ordens(c.optInt("adotadas"))
        LinhasDeRotuloEValor(linhas)
    }
    // FIX 9a (17/12/2026, como no iOS): a leitura do contrato de cada token comprado fora da lista, com o mesmo cartao da
    // revisao de uma ordem so; o aceite do risco alto e o "Ler de novo" montam a rodada de novo antes de qualquer envio.
    val contratos = c.optJSONArray("contratos") ?: JSONArray()
    for (i in 0 until contratos.length()) {
        val contrato = contratos.optJSONObject(i) ?: continue
        val chave = contrato.optString("id")
        val cartao = contrato.optJSONObject("cartao") ?: continue
        Column(verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
            Text(contrato.optString("titulo"), style = estilo(Tipo.rotulo), color = Paleta.tintaSuave)
            app.escalibur.wallet.ui.carteira.CartaoDaLeitura(
                cartao, tentando = ocupado,
                aoTentarDeNovo = if (contrato.optBoolean("ilegivel")) ({ aoLerDeNovo(chave) }) else null,
            ) {
                cartao.optString("refusesTrade").takeIf { cartao.has("refusesTrade") && it.isNotEmpty() }?.let {
                    Text(it, style = estilo(Tipo.nota), color = Paleta.baixa, modifier = Modifier.padding(top = Espaco.base))
                }
                cartao.optString("riskConsent").takeIf { cartao.has("riskConsent") && it.isNotEmpty() }?.let {
                    Aceite(contrato.optBoolean("aceito"), it, Modifier.padding(top = Espaco.base), habilitado = !ocupado,
                           fundo = androidx.compose.ui.graphics.Color.Transparent, respiro = 0.dp) { marcou -> aoAceitar(chave, marcou) }
                }
            }
        }
    }
    val redes = c.optJSONArray("redes") ?: JSONArray()
    for (i in 0 until redes.length()) {
        val rede = redes.optJSONObject(i) ?: continue
        Column(verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
            // L5 (17/12/2026, como no iOS): uma unidade por linha da tabela; a do lote diz as duas quando o par conta duas ordens.
            TituloDaSecao(rede.optString("nome"))
            val tabela = mutableListOf(t("No lote") to linhasEOrdens(rede.optInt("cancelar"), rede.optInt("cancelarCoW") + rede.optInt("cancelarUmInch")))
            if (rede.optInt("cancelarCoW") > 0) tabela += t("Cancelar na CoW") to (ordens(rede.optInt("cancelarCoW")) + " · " + t("sem taxa"))
            if (rede.optInt("cancelarUmInch") > 0) tabela += t("Cancelar na 1inch") to (ordens(rede.optInt("cancelarUmInch")) +
                (rede.opcional("taxaUmInch")?.let { " · " + t("até %@", it) } ?: ""))
            if (rede.optInt("criarCoW") > 0) tabela += t("Criar na CoW") to ordens(rede.optInt("criarCoW"))
            if (rede.optInt("criarUmInch") > 0) tabela += t("Criar na 1inch") to ordens(rede.optInt("criarUmInch"))
            if (rede.optInt("criarDuas") > 0) tabela += t("Criar nas duas") to linhasEOrdens(rede.optInt("criarDuas"), rede.optInt("criarDuas") * 2)
            if (rede.optInt("naoMudam") > 0) tabela += t("Com o prazo da que fica") to ordens(rede.optInt("naoMudam"))
            Cartao { LinhasDeRotuloEValor(tabela) }
            LinhasDoLote(rede.optJSONArray("linhas"), chave = rede.optString("id") + "|cancelar")
        }
    }
    val falharam = c.optJSONArray("falharam") ?: JSONArray()
    for (i in 0 until falharam.length()) {
        val rede = falharam.optJSONObject(i) ?: continue
        Text(t("%@: não foi possível montar. %@ Nada desta rede é cancelado.", rede.optString("nome"), rede.optString("motivo")), style = estilo(Tipo.nota), color = Paleta.cautela)
    }
    GruposDeFora(c.optJSONArray("grupos"))
}

/** "Ficam como estão" agrupado pelo motivo (nota 7 do Kit): o motivo uma vez, a conta em ordens, ate 5 linhas e "Ver todas". */
@Composable
private fun GruposDeFora(grupos: JSONArray?) {
    if (grupos == null || grupos.length() == 0) return
    Column(verticalArrangement = Arrangement.spacedBy(Espaco.sm)) {
        TituloDaSecao(t("Ficam como estão"))
        for (i in 0 until grupos.length()) {
            val grupo = grupos.optJSONObject(i) ?: continue
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(grupo.optString("motivo"), style = estilo(Tipo.corpo), color = Paleta.tinta)
                Text(ordens(grupo.optInt("ordens")), style = estilo(Tipo.nota), color = Paleta.tintaApagada)
                LinhasDoLote(grupo.optJSONArray("linhas"), chave = "grupo|" + grupo.optString("motivo"))
            }
        }
    }
}

@Composable
private fun ColumnScope.AndamentoDoLote(a: JSONObject, moedas: JSONArray?, avisa: Boolean) {
    val provando = a.optString("fase") == "provando"
    // Auditoria 2 do Kit (17/12/2026), A6: a montagem que a 1inch limitou, refeita sozinha.
    // Auditoria 4 (17/12/2026), item 6: "parada" e a mesma espera depois do teto de 10 minutos ("Conferir de novo", abaixo).
    val esperandoA1inch = a.optString("fase") == "esperando" || a.optString("fase") == "parada"
    Column(Modifier.fillMaxWidth().padding(vertical = Espaco.md), horizontalAlignment = Alignment.CenterHorizontally,
           verticalArrangement = Arrangement.spacedBy(Espaco.md)) {
        LogosDoLote(moedas, 36.dp)
        Text(when {
                 esperandoA1inch -> t("Preparando as ordens novas")
                 provando -> t("Conferindo os cancelamentos")
                 else -> t("Cancelando as ordens")
             },
             style = estilo(Tipo.corpo), color = Paleta.tinta, textAlign = TextAlign.Center)
        // FIX 9c (17/12/2026): uma conta so, de todas as redes ("Cancelando: 37 de 100", "Confirmando: 91 de 100").
        if (!provando) a.opcional("linha")?.let {
            Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave, textAlign = TextAlign.Center)
        }
        if (provando) {
            Text(a.opcional("linha") ?: t("Confirmando: %@ de %@", "${a.optInt("provadas")}", "${a.optInt("provadas") + a.optInt("esperando")}"),
                 style = estilo(Tipo.nota), color = Paleta.tintaSuave, textAlign = TextAlign.Center)
            // A barra da espera: ate o teto de 3 minutos, depois as prontas seguem e o resto fica para depois.
            val fracao = (a.optInt("segundos").toFloat() / maxOf(a.optInt("teto"), 1)).coerceIn(0f, 1f)
            Box(Modifier.fillMaxWidth().height(4.dp).clip(CircleShape).background(Paleta.trilho)) {
                Box(Modifier.fillMaxWidth(fracao).fillMaxHeight().clip(CircleShape).background(Paleta.acento))
            }
            // A1: as provas prontas e os termos da 1inch das novas ainda chegando.
            if (a.optBoolean("preparando")) {
                Text(t("Preparando as ordens novas"), style = estilo(Tipo.nota), color = Paleta.tintaSuave, textAlign = TextAlign.Center)
            }
        }
        // A2: por que a rodada espera agora (a 1inch limitando); some quando o nucleo manda nil.
        a.opcional("espera")?.let {
            Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave, textAlign = TextAlign.Center)
        }
        if (a.optBoolean("podeFechar")) {
            // Bug hunt 3: sem o aviso do sistema (passphrase, ou a permissao negada), o que acontece de verdade.
            Text(if (avisa) t("Pode fechar: o app avisa quando der para criar as novas.")
                 else t("Pode fechar: as que faltam ficam no cartão da lista de ordens, para criar quando você abrir o app."),
                 style = estilo(Tipo.nota), color = Paleta.tintaApagada, textAlign = TextAlign.Center)
        }
    }
    val redes = a.optJSONArray("redes") ?: JSONArray()
    Cartao {
        for (i in 0 until redes.length()) {
            val rede = redes.optJSONObject(i) ?: continue
            val estado = rede.optString("estado")
            Row(Modifier.fillMaxWidth().heightIn(min = Altura.linhaCompacta), verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                Box(Modifier.size(22.dp), contentAlignment = Alignment.Center) {
                    when (estado) {
                        "pronto" -> Box(Modifier.size(10.dp).clip(CircleShape).background(Paleta.alta))
                        "falhou" -> Box(Modifier.size(10.dp).clip(CircleShape).background(Paleta.baixa))
                        else -> Girando(Paleta.tintaSuave, 18.dp)
                    }
                }
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Text(rede.optString("nome"), style = estilo(Tipo.linha), color = Paleta.tinta)
                    Text(rede.optString("texto"), style = estilo(Tipo.nota),
                         color = if (estado == "falhou") Paleta.cautela else Paleta.tintaSuave)
                }
                if (rede.optInt("ordens") > 0) Text(ordens(rede.optInt("ordens")), style = estilo(Tipo.nota), color = Paleta.tintaApagada)
            }
        }
    }
    val avisos = a.optJSONArray("avisos")
    for (i in 0 until (avisos?.length() ?: 0)) Text(avisos!!.optString(i), style = estilo(Tipo.nota), color = Paleta.cautela)
}

@Composable
private fun ColumnScope.RevisaoDasNovas(c: JSONObject, aceitePreco: Boolean, aoMarcarPreco: (Boolean) -> Unit, aceiteDuas: Boolean,
                                         aoMarcarDuas: (Boolean) -> Unit, aceiteAntigas: Boolean, aoMarcarAntigas: (Boolean) -> Unit,
                                         habilitado: Boolean) {
    // Build 28, A5: as redes cujo cancelamento nao saiu nesta rodada, no alto, com o motivo: nada delas e criado agora.
    val falharam = c.optJSONArray("falharam") ?: JSONArray()
    if (falharam.length() > 0) {
        Cartao {
            Text(t("Redes que não cancelaram"), style = estilo(Tipo.linha), color = Paleta.cautela)
            for (i in 0 until falharam.length()) {
                val rede = falharam.optJSONObject(i) ?: continue
                Text(rede.optString("nome") + ": " + rede.optString("motivo"), style = estilo(Tipo.nota), color = Paleta.tintaSuave,
                     modifier = Modifier.padding(top = Espaco.xxs))
            }
        }
    }
    Text(t("Os cancelamentos foram confirmados na rede. Confira as ordens novas: cada uma vende o que restava, pelo mesmo mínimo."),
         style = estilo(Tipo.corpo), color = Paleta.tintaSuave)
    val redes = c.optJSONArray("redes") ?: JSONArray()
    for (i in 0 until redes.length()) {
        val rede = redes.optJSONObject(i) ?: continue
        Column(verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
            TituloDaSecao(rede.optString("nome"), t("%lld ordens novas", rede.optInt("novas")))
            // Auditoria F3: as transacoes na rede e a taxa maxima (so mensagens da CoW: sem transacao e sem taxa).
            Text(rede.opcional("taxa")?.let { t("Na rede: %lld transações, taxa até %@", rede.optInt("transacoes"), it) } ?: t("Sem transação na rede, sem taxa"),
                 style = estilo(Tipo.nota), color = Paleta.tintaSuave)
            // M2 da auditoria do Kit (17/12/2026, como no iOS): todas as autorizacoes do bloco, fora da lista que recolhe.
            val autorizacoesDaRede = rede.optJSONArray("autorizacoes") ?: JSONArray()
            if (autorizacoesDaRede.length() > 0) {
                Cartao {
                    for (k in 0 until autorizacoesDaRede.length()) {
                        Text(autorizacoesDaRede.optString(k), style = estilo(Tipo.nota), color = Paleta.tinta,
                             modifier = if (k > 0) Modifier.padding(top = Espaco.sm) else Modifier)
                    }
                }
            }
            val lista = rede.optJSONArray("ordens") ?: JSONArray()
            var todas by remember(rede.optString("id")) { mutableStateOf(false) }
            for (j in 0 until if (todas) lista.length() else minOf(lista.length(), 5)) {
                val ordem = lista.optJSONObject(j) ?: continue
                ordem.optJSONObject("linha")?.let { LinhaDoLote(it) }
                val autorizacoes = ordem.optJSONArray("autorizacoes") ?: JSONArray()
                for (k in 0 until autorizacoes.length()) Text(autorizacoes.optString(k), style = estilo(Tipo.nota), color = Paleta.tinta)
                // M9 (17/12/2026, como no iOS): sem preco de mercado nao e "abaixo do preco": o rotulo diz o que e.
                if (ordem.optBoolean("semPreco")) Text(t("Sem preço de mercado para comparar"), style = estilo(Tipo.rotulo), color = Paleta.cautela)
                else if (ordem.optBoolean("abaixo")) Text(t("Abaixo do preço de agora"), style = estilo(Tipo.rotulo), color = Paleta.cautela)
                // Pentest de 15/12/2026, A4: os avisos do plano desta ordem, ja traduzidos pelo nucleo.
                val avisos = ordem.optJSONArray("avisos") ?: JSONArray()
                for (k in 0 until avisos.length()) Text(avisos.optString(k), style = estilo(Tipo.nota), color = Paleta.cautela)
            }
            if (!todas && lista.length() > 5) {
                Text(t("Ver todas (%lld)", lista.length()), style = estilo(Tipo.acao), color = Paleta.tinta,
                     modifier = Modifier.clickable { todas = true }.padding(vertical = Espaco.sm))
            }
            if (rede.optInt("mais") > 0) {
                Text(t("Depois destas, mais %lld na confirmação seguinte.", rede.optInt("mais")), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
            }
            // A2: as que a 1inch limitou seguem sozinhas na confirmacao seguinte (nao e recusa: nada de "Tentar de novo").
            rede.opcional("espera")?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave) }
        }
    }
    if (c.optInt("esperando") > 0) {
        Text(t("Ainda confirmando o cancelamento") + ": " + ordens(c.optInt("esperando")) + ". " +
             t("O cancelamento ainda não foi confirmado. O app pergunta quando der para criar a nova."),
             style = estilo(Tipo.nota), color = Paleta.tintaSuave)
    }
    c.opcional("aceitePreco")?.let { Aceite(aceitePreco, it, habilitado = habilitado, aoMudar = aoMarcarPreco) }
    c.opcional("aceiteDuas")?.let { Aceite(aceiteDuas, it, habilitado = habilitado, aoMudar = aoMarcarDuas) }
    c.opcional("aceiteAntigas")?.let { Aceite(aceiteAntigas, it, habilitado = habilitado, aoMudar = aoMarcarAntigas) }
    val deFora = c.optJSONArray("deFora")
    if ((deFora?.length() ?: 0) > 0) {
        TituloDaSecao(t("Não entram agora"))
        LinhasDoLote(deFora, chave = "deFora")
    }
}

@Composable
private fun ColumnScope.EnvioDoLote(e: JSONObject) {
    val feitas = e.optInt("feitas")
    val total = maxOf(e.optInt("total"), 1)
    Text(t("Criando: %@ de %@", "$feitas", "${e.optInt("total")}"), style = estilo(Tipo.cabecalho), color = Paleta.tinta)
    // A barra do andamento: o trilho e o acento, sem cor nova.
    Box(Modifier.fillMaxWidth().height(6.dp).clip(CircleShape).background(Paleta.trilho)) {
        Box(Modifier.fillMaxWidth(feitas.coerceIn(0, total).toFloat() / total).fillMaxHeight().clip(CircleShape).background(Paleta.acento))
    }
    val redes = e.optJSONArray("redes") ?: JSONArray()
    Cartao {
        LinhasDeRotuloEValor((0 until redes.length()).mapNotNull { redes.optJSONObject(it) }.map { rede ->
            rede.optString("nome") to "${rede.optInt("feitas")}/${rede.optInt("total")}"
        })
    }
    // Auditoria 2, A2: a rede esperando a 1inch liberar; as linhas seguem "Enviando…" (nada foi descartado).
    e.opcional("espera")?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave) }
    LinhasDoLote(e.optJSONArray("linhas"), limite = 8, chave = "envio")
}

@Composable
private fun ColumnScope.ResumoDoLote(r: JSONObject) {
    // Nota 6 do Kit: no topo, o resultado.
    val estado = r.optString("estado")
    val (cor, fundo) = when (estado) {
        "ok" -> Paleta.alta to Paleta.altaFundo
        "parcial" -> Paleta.cautela to Paleta.cautelaFundo
        // Bug hunt 4: nada falhou, os cancelamentos ainda confirmam: neutro.
        "esperando" -> Paleta.tintaSuave to Paleta.trilho
        else -> Paleta.baixa to Paleta.baixaFundo
    }
    Column(Modifier.fillMaxWidth().padding(vertical = Espaco.md), horizontalAlignment = Alignment.CenterHorizontally,
           verticalArrangement = Arrangement.spacedBy(Espaco.sm)) {
        Box(Modifier.size(56.dp).clip(CircleShape).background(fundo), contentAlignment = Alignment.Center) {
            if (estado == "esperando") Girando(cor, 22.dp)
            else Text(if (estado == "ok") "✓" else if (estado == "parcial") "!" else "×", style = estilo(Tipo.titulo), color = cor)
        }
        Text(if (estado == "esperando") t("Ainda confirmando %lld cancelamentos", r.optInt("esperando"))
             // A5: so adotadas criadas nesta rodada: a conta delas, nunca "nenhuma".
             else if (r.optInt("recriadas") == 0 && r.optInt("adotadasCriadas") > 0) t("%@ de %@ ordens recriadas", "${r.optInt("adotadasCriadas")}", "${r.optInt("adotadas")}")
             else if (r.optInt("recriadas") == 0) t("Nenhuma ordem foi recriada") else t("%@ de %@ ordens recriadas", "${r.optInt("recriadas")}", "${r.optInt("total")}"), style = estilo(Tipo.titulo), color = Paleta.tinta,
             textAlign = TextAlign.Center)
    }
    Cartao {
        val linhas = mutableListOf(t("Canceladas") to ordens(r.optInt("canceladas")), t("Criadas") to ordens(r.optInt("recriadas")))
        if (r.optInt("ficaram") > 0) linhas += t("Ficam como estão") to ordens(r.optInt("ficaram"))
        if (r.optInt("esperando") > 0) linhas += t("Ainda confirmando o cancelamento") to ordens(r.optInt("esperando"))
        LinhasDeRotuloEValor(linhas)
    }
    // Build 28, A5 (como no iOS): as adotadas de uma rodada anterior, fora destas contas.
    if (r.optInt("adotadas") > 0) {
        Text(t("Fora destas contas: %lld já canceladas antes, só falta criar (%lld criadas).", r.optInt("adotadas"), r.optInt("adotadasCriadas")),
             style = estilo(Tipo.nota), color = Paleta.tintaSuave)
    }
    val redes = r.optJSONArray("redes") ?: JSONArray()
    if (redes.length() > 1 || (0 until redes.length()).any { redes.optJSONObject(it)?.optInt("esperando") ?: 0 > 0 }) {
        Cartao {
            LinhasDeRotuloEValor((0 until redes.length()).mapNotNull { redes.optJSONObject(it) }.map { rede ->
                rede.optString("nome") to t("Criadas") + ": " + "${rede.optInt("recriadas")}/${rede.optInt("canceladas")}" +
                    (if (rede.optInt("esperando") > 0) " · " + t("Ainda confirmando o cancelamento") + ": " + ordens(rede.optInt("esperando")) else "")
            })
        }
    }
    // Auditoria 2, A2: o envio parou porque a 1inch limitou alem da paciencia; as que faltam ficam para a retomada.
    r.opcional("espera")?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave) }
    val falhas = r.optJSONArray("falhas")
    if ((falhas?.length() ?: 0) > 0) {
        Column(verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
            // Re-auditoria R3: em linhas (a unidade do lote), sem as linhas de rede.
            TituloDaSecao(t("Não criadas"), ordens((0 until falhas!!.length()).count { falhas.optJSONObject(it)?.optString("id")?.startsWith("rede:") == false }))
            LinhasDoLote(falhas, chave = "falhas")
            // Correcao I (14/12/2026): nem toda linha daqui tem a antiga cancelada (as que sairam do lote, as gemeas sem antiga).
            Text(t("Cada linha diz o que aconteceu com a ordem antiga. Onde ela já foi cancelada, o app pergunta de novo se quer criar a nova; nada é criado sem você."),
                 style = estilo(Tipo.nota), color = Paleta.tintaSuave)
        }
    }
    val criadas = r.optJSONArray("criadas")
    if ((criadas?.length() ?: 0) > 0) {
        Column(verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
            TituloDaSecao(t("Criadas"), ordens(r.optInt("recriadas")))
            LinhasDoLote(criadas, chave = "criadas")
        }
    }
    // Auditoria 2, item 7: as linhas da 1inch sem base da prova do cancelamento, listadas com o motivo (contadas acima).
    GruposDeFora(r.optJSONArray("semBase"))
}

/**
 * A faixa fixa no alto da lista de ordens abertas (nota 4 do Kit): "N ordens canceladas esperando ser recriadas" e "Criar agora",
 * que abre o lote na criacao (ou no andamento, se alguma ainda espera a prova). Relida com a lista, de 6 em 6 s.
 */
@Composable
internal fun FaixaDeRecriar(recriar: JSONObject?) {
    val n = recriar?.optInt("ordens") ?: 0
    if (n <= 0 || RenovarTodas.abertas > 0) return
    val antigas = recriar?.optJSONArray("antigas") ?: JSONArray()
    Row(Modifier.fillMaxWidth().clip(androidx.compose.foundation.shape.RoundedCornerShape(14.dp)).background(Paleta.cautelaFundo)
            .padding(horizontal = Espaco.md, vertical = Espaco.sm),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
        // Bug hunt 9: "esperando ser recriadas" so com todas prontas (a prova lida); senao, "em curso".
        val prontas = recriar?.optInt("prontas") ?: 0
        Text(if (prontas >= n) t("%lld ordens canceladas esperando ser recriadas", n) else t("%lld renovações em curso", n),
             style = estilo(Tipo.nota), color = Paleta.tinta, modifier = Modifier.weight(1f))
        Box(Modifier.height(34.dp).clip(CircleShape).background(Paleta.acento)
                .clickable { RenovarTodas.retomar((0 until antigas.length()).map { antigas.optString(it) }) }
                .padding(horizontal = Espaco.md), contentAlignment = Alignment.Center) {
            Text(t("Criar agora"), style = estilo(Tipo.rotulo), color = Paleta.sobreAcento)
        }
    }
}
