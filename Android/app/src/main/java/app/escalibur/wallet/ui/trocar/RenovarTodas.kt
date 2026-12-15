package app.escalibur.wallet.ui.trocar

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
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
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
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
import app.escalibur.wallet.ui.enviar.PedidoDePassphrase
import app.escalibur.wallet.ui.principal.Navegacao
import app.escalibur.wallet.ui.receber.opcional
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import java.util.Date

/**
 * "Renovar todas" em lote na carteira quente (pedido do dono, 14/12/2026), o `RenewAllFlow` do iOS: uma confirmacao para
 * cancelar (por rede: as da CoW numa assinatura so, sem taxa; as da 1inch numa transacao so), a espera da prova de que
 * nenhuma executou, e uma confirmacao para criar as novas (ate 20 por confirmacao). Quem decide tudo e o nucleo
 * (`RenovacaoEmLote`, com o condutor do Kit): a tela so mostra o retrato dele e devolve o toque do dono, com a credencial.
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

    /** Da pergunta "Criar as N ordens novas agora?": as trocas prontas, pelo id da antiga. */
    fun retomar(antigas: List<String>) {
        Navegacao.cobrir { TelaDoLote("ordens.renovarTodas.retomar", JSONObject().put("antigas", JSONArray(antigas))) }
    }
}

@Composable
private fun TelaDoLote(metodo: String, corpo: JSONObject) {
    val escopo = rememberCoroutineScope()
    val dono = LocalLifecycleOwner.current
    var r by remember { mutableStateOf<JSONObject?>(null) }
    // A chamada em curso daqui (a confirmacao com a credencial, uma passada da espera): os botoes esperam.
    var trabalhando by remember { mutableStateOf(false) }
    // O texto da recusa da credencial (PIN, passphrase), que o nucleo devolve como erro e nao no retrato.
    var recusa by remember { mutableStateOf<String?>(null) }
    var aceitePreco by remember { mutableStateOf(false) }
    var aceiteDuas by remember { mutableStateOf(false) }
    var saiu by remember { mutableStateOf(false) }
    // Pentest de 15/12/2026, M2: o numero desta tela, dado ao abrir. A tela que sai ainda montando (sem o id do lote) fecha
    // o lote dela por ele, e nunca o de outra tela.
    val numero = remember { java.util.UUID.randomUUID().toString() }

    fun mostrar(novo: JSONObject?) {
        if (novo == null) return
        // A revisao nova (outro plano) pede as marcas de novo, como no iOS.
        val planoAntes = r?.optJSONObject("criacao")?.optString("plano")
        val planoAgora = novo.optJSONObject("criacao")?.optString("plano")
        if (planoAgora != planoAntes) { aceitePreco = false; aceiteDuas = false }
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
        Navegacao.fechar()
    }
    // A tela que sai sem o toque (o app travou e as telas cobertas sairam): o lote no nucleo sai junto.
    // Pentest de 15/12/2026, M2: tambem a que sai ainda "Montando o lote…" (antes, sem retrato, o lote ficava segurando as
    // trocas ate o app fechar).
    DisposableEffect(Unit) {
        RenovarTodas.abriu()
        onDispose {
            RenovarTodas.saiu()
            if (!saiu) soltar()
        }
    }
    // M2: a tela viva da sinal de 30 em 30 s; sem sinal por 2 minutos, fora de um passo, o nucleo solta as trocas do lote.
    LaunchedEffect(Unit) {
        while (true) {
            delay(30_000)
            if (saiu) break
            runCatching { Api.objeto("ordens.renovarTodas.retrato") }
        }
    }

    LaunchedEffect(Unit) {
        try {
            mostrar(Api.objeto(metodo, JSONObject(corpo.toString()).put("tela", numero)))
        } catch (_: FalhaDoNucleo) {
            Avisos.mostrar(t("Nenhuma ordem pôde entrar no lote. As ordens continuam como estavam."), Avisos.Tipo.falha)
            fechar()
        }
    }
    // O andamento do envio, que o nucleo avisa sem a tela perguntar.
    LaunchedEffect(Unit) {
        // Pentest de 15/12/2026, I4: so o retrato DESTE lote (o de outro lote, de uma tela que ja saiu, nao muda esta).
        Eventos.eventos.filter { it.nome == "renovarTodas" }.collect { evento ->
            runCatching {
                val novo = JSONObject(evento.json)
                val meu = r?.optString("id")
                if (meu != null && novo.optString("id") == meu) mostrar(novo)
            }
        }
    }
    val etapa = r?.optString("etapa") ?: "montando"
    // A espera: uma passada a cada 15 s, so com a tela na frente.
    LaunchedEffect(etapa == "esperando") {
        if (etapa != "esperando") return@LaunchedEffect
        dono.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            while (true) {
                delay(15_000)
                if (trabalhando) continue
                val novo = runCatching { Api.objeto("ordens.renovarTodas.estado") }.getOrNull()
                if (novo == null) { fechar(); return@repeatOnLifecycle }
                mostrar(novo)
                if (novo.optString("etapa") != "esperando") return@repeatOnLifecycle
            }
        }
    }
    // Criando as ordens: a tela nao apaga no meio.
    val vista = LocalView.current
    val enviando = etapa == "enviando"
    DisposableEffect(enviando) {
        vista.keepScreenOn = enviando
        onDispose { vista.keepScreenOn = false }
    }
    val ocupado = trabalhando || r?.optBoolean("ocupado") == true
    // Enviando, ou com a confirmacao daqui em curso: a tela nao fecha (o voltar nao faz nada), como a revisao de uma ordem. A
    // passada da espera nao prende: fechar no meio dela espera so ela terminar, no nucleo.
    val presa = trabalhando || enviando
    BackHandler(enabled = true) { if (!presa) fechar() }

    /** A confirmacao: a passphrase antes (se a carteira tem), depois a biometria ou o PIN, para o plano que a tela mostra. */
    fun confirmar(metodoDaConfirmacao: String, extra: JSONObject, motivo: String, pedidoDaPassphrase: String?, naoSaiu: String) {
        val atual = r ?: return
        if (trabalhando) return
        escopo.launch {
            recusa = null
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
                // A passphrase vai ao nucleo antes do PIN, num buffer seguro dele, e a daqui sai zerada ja (como na revisao de uma
                // ordem). Entregue com o app ja no fundo, nada segue.
                passphrase?.let { Api.comSegredo("passphrase.entregar", JSONObject(), it.bytes) }
                if (passphrase != null && !Ciclo.primeiroPlano) return@launch
                Autorizacao.tentando(motivo) { credencial ->
                    val pedido = JSONObject(extra.toString()).put("credencial", credencial.json())
                    passphrase?.folga?.let { pedido.put("folga", it) }
                    mostrar(Api.comSegredo(metodoDaConfirmacao, pedido, *credencial.partes()))
                }
            } catch (falha: FalhaDoNucleo) {
                if (falha.codigo == "troca.semOrdem") { fechar(); return@launch }
                mostrar(runCatching { Api.objeto("ordens.renovarTodas.retrato") }.getOrNull())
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

    fun passo(metodoDoPasso: String) {
        if (trabalhando) return
        escopo.launch {
            recusa = null
            trabalhando = true
            try {
                mostrar(Api.objeto(metodoDoPasso))
            } catch (_: FalhaDoNucleo) {
                fechar()
            } finally {
                trabalhando = false
            }
        }
    }

    val atual = r
    Column(Modifier.fillMaxSize().background(Paleta.vazio).statusBarsPadding().navigationBarsPadding()) {
        CabecalhoDaFolha(atual?.optString("titulo")?.ifEmpty { null } ?: t("Renovar todas"), if (presa) null else ({ fechar() }))
        Column(
            Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = Espaco.margem)
                .padding(top = Espaco.md, bottom = Espaco.md),
            verticalArrangement = Arrangement.spacedBy(Espaco.lg),
        ) {
            when (etapa) {
                "montando" -> Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                    Girando(Paleta.tintaSuave, 18.dp)
                    Text(atual?.opcional("texto") ?: t("Montando o lote…"), style = estilo(Tipo.corpo), color = Paleta.tintaSuave)
                }
                "falhou" -> Text(atual?.opcional("texto") ?: "", style = estilo(Tipo.corpo), color = Paleta.tinta)
                "cancelar" -> atual?.optJSONObject("cancelamento")?.let { RevisaoDoCancelamentoEmLote(it) }
                "esperando" -> atual?.optJSONObject("espera")?.let { EsperaDoLote(it) }
                "criar" -> atual?.optJSONObject("criacao")?.let { c ->
                    RevisaoDasNovas(c, aceitePreco, { aceitePreco = it }, aceiteDuas, { aceiteDuas = it }, habilitado = !ocupado)
                }
                "enviando" -> atual?.optJSONObject("envio")?.let { EnvioDoLote(it) }
                "resumo" -> atual?.optJSONObject("resumo")?.let { ResumoDoLote(it) }
            }
            // A nota do nucleo (os dados venceram, a fila da conta, a recusa antes de assinar) e a da credencial.
            for (texto in listOfNotNull(atual?.opcional("nota"), recusa).distinct()) {
                Text(texto, style = estilo(Tipo.nota), color = Paleta.cautela)
            }
        }
        // O rodape: os botoes de cada etapa.
        Column(Modifier.fillMaxWidth().padding(horizontal = Espaco.margem).padding(top = Espaco.xs, bottom = Espaco.md),
               verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
            when (etapa) {
                "cancelar" -> {
                    val c = atual?.optJSONObject("cancelamento")
                    BotaoPrimario(t("Cancelar as ordens"), carregando = ocupado) {
                        val plano = c?.optString("plano") ?: return@BotaoPrimario
                        confirmar("ordens.renovarTodas.cancelar", JSONObject().put("plano", plano), t("Cancelar as ordens"),
                                  t("Para cancelar as ordens de %@, digite a passphrase. Depois vem a biometria ou o PIN, como sempre.",
                                    atual?.optString("nomeDaCarteira") ?: ""),
                                  t("O cancelamento não saiu. A ordem continua aberta."))
                    }
                }
                "esperando" -> {
                    if ((atual?.optJSONObject("espera")?.optInt("cowAbertas") ?: 0) > 0) {
                        BotaoSecundario(t("Cancelar na CoW de novo"), ligado = !ocupado) { passo("ordens.renovarTodas.cowDeNovo") }
                    }
                    BotaoTerciario(t("Fechar e avisar depois"), Modifier.fillMaxWidth()) { if (!presa) fechar() }
                }
                "criar" -> {
                    val c = atual?.optJSONObject("criacao")
                    val ordens = c?.optJSONArray("ordens")?.length() ?: 0
                    val precisaPreco = c?.opcional("aceitePreco") != null
                    val precisaDuas = c?.opcional("aceiteDuas") != null
                    BotaoPrimario(if (ordens == 1) t("Criar a ordem nova") else t("Criar as %lld ordens novas", ordens),
                                  ligado = ordens > 0 && (!precisaPreco || aceitePreco) && (!precisaDuas || aceiteDuas), carregando = ocupado) {
                        val plano = c?.optString("plano") ?: return@BotaoPrimario
                        // As marcas vao pelo id da antiga de cada ordem abaixo do preco: o nucleo confere que todas estao aqui.
                        val aceites = if (precisaPreco && aceitePreco) c?.optJSONArray("abaixo") ?: JSONArray() else JSONArray()
                        confirmar("ordens.renovarTodas.criar",
                                  JSONObject().put("plano", plano).put("aceites", aceites).put("duas", precisaDuas && aceiteDuas),
                                  t("Criar as ordens novas"), null, t("A ordem não saiu. Nada foi debitado."))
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

@Composable
private fun ColumnScope.ListaDoLote(titulo: String, linhas: JSONArray?) {
    if (linhas == null || linhas.length() == 0) return
    Column(verticalArrangement = Arrangement.spacedBy(Espaco.sm)) {
        Text(titulo, style = estilo(Tipo.rotulo), color = Paleta.tintaApagada)
        for (i in 0 until linhas.length()) {
            val linha = linhas.optJSONObject(i) ?: continue
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(linha.optString("titulo"), style = estilo(Tipo.linha), color = Paleta.tinta)
                Text(linha.optString("detalhe"), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
            }
        }
    }
}

@Composable
private fun ColumnScope.RevisaoDoCancelamentoEmLote(c: JSONObject) {
    Text(t("Primeiro, as ordens antigas são canceladas: as da CoW numa assinatura só, sem taxa; as da 1inch numa transação só, com a taxa da rede. Depois de a rede provar que nenhuma executou, as novas são criadas, numa confirmação."),
         style = estilo(Tipo.corpo), color = Paleta.tintaSuave)
    c.optJSONObject("rede")?.let { rede ->
        Cartao {
            Text(rede.optString("nome"), style = estilo(Tipo.cabecalho), color = Paleta.tinta, modifier = Modifier.padding(bottom = Espaco.xs))
            val linhas = mutableListOf<Pair<String, String>>()
            if (rede.optInt("cancelarCoW") > 0) linhas += t("Cancelar na CoW") to t("%lld · sem taxa", rede.optInt("cancelarCoW"))
            if (rede.optInt("cancelarUmInch") > 0) linhas += t("Cancelar na 1inch") to t("%lld · até %@", rede.optInt("cancelarUmInch"), rede.opcional("taxaUmInch") ?: "")
            if (rede.optInt("criarCoW") > 0) linhas += t("Criar na CoW") to "${rede.optInt("criarCoW")}"
            if (rede.optInt("criarUmInch") > 0) linhas += t("Criar na 1inch") to "${rede.optInt("criarUmInch")}"
            if (rede.optInt("criarNasDuas") > 0) linhas += t("Criar nas duas") to "${rede.optInt("criarNasDuas")}"
            if (rede.optInt("gemeas") > 0) linhas += t("Com o prazo da que fica") to "${rede.optInt("gemeas")}"
            if (rede.optInt("trintaDias") > 0) linhas += t("Prazo de 30 dias") to "${rede.optInt("trintaDias")}"
            if (rede.optInt("naoMudam") > 0) linhas += t("Não mudam") to "${rede.optInt("naoMudam")}"
            LinhasDeRotuloEValor(linhas)
        }
    }
    ListaDoLote(t("Ficam como estão"), c.optJSONArray("deFora"))
}

@Composable
private fun ColumnScope.EsperaDoLote(e: JSONObject) {
    Row(verticalAlignment = Alignment.Top, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
        Girando(Paleta.tintaSuave, 18.dp, Modifier.padding(top = 2.dp))
        Column(verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
            Text(t("Conferindo na rede que as ordens foram canceladas e que nenhuma executou."), style = estilo(Tipo.corpo), color = Paleta.tinta)
            Text(t("Leva até uns %lld minutos. Pode fechar: o app pergunta quando der para criar as novas.", e.optInt("minutos")),
                 style = estilo(Tipo.nota), color = Paleta.tintaSuave)
        }
    }
    e.optJSONObject("rede")?.let { rede ->
        Cartao {
            Text(rede.optString("nome"), style = estilo(Tipo.cabecalho), color = Paleta.tinta, modifier = Modifier.padding(bottom = Espaco.xs))
            val linhas = mutableListOf(t("Provadas") to "${rede.optInt("provadas")}", t("Esperando") to "${rede.optInt("esperando")}")
            if (rede.optInt("sairam") > 0) linhas += t("Saíram do lote") to "${rede.optInt("sairam")}"
            LinhasDeRotuloEValor(linhas)
        }
    }
    val abertas = e.optInt("cowAbertas")
    if (abertas > 0) {
        Text(t("A CoW ainda mostra %lld ordem(ns) aberta(s). Sem o cancelamento, nada é criado no lugar delas.", abertas),
             style = estilo(Tipo.nota), color = Paleta.cautela)
    }
    val avisos = e.optJSONArray("avisos")
    for (i in 0 until (avisos?.length() ?: 0)) Text(avisos!!.optString(i), style = estilo(Tipo.nota), color = Paleta.cautela)
}

@Composable
private fun ColumnScope.RevisaoDasNovas(c: JSONObject, aceitePreco: Boolean, aoMarcarPreco: (Boolean) -> Unit, aceiteDuas: Boolean,
                                         aoMarcarDuas: (Boolean) -> Unit, habilitado: Boolean) {
    Text(t("Os cancelamentos foram provados na %@. Confira as ordens novas: cada uma vende o que restava, pelo mesmo mínimo.", c.optString("rede")),
         style = estilo(Tipo.corpo), color = Paleta.tintaSuave)
    val ordens = c.optJSONArray("ordens") ?: JSONArray()
    for (i in 0 until ordens.length()) {
        val ordem = ordens.optJSONObject(i) ?: continue
        Cartao {
            Text(ordem.optString("vende"), style = estilo(Tipo.linha), color = Paleta.tinta, modifier = Modifier.padding(bottom = Espaco.xs))
            LinhasDeRotuloEValor(listOf(
                t("Mínimo") to ordem.optString("minimo"),
                t("Preço") to ordem.optString("preco"),
                t("Livro") to ordem.optString("livros"),
                t("Prazo") to ordem.optString("prazo"),
            ))
            if (ordem.optBoolean("abaixo")) {
                Text(t("Abaixo do preço de agora"), style = estilo(Tipo.rotulo), color = Paleta.cautela, modifier = Modifier.padding(top = Espaco.xs))
            }
            // Pentest de 15/12/2026, A4: os avisos do plano desta ordem, ja traduzidos pelo nucleo.
            val avisos = ordem.optJSONArray("avisos") ?: JSONArray()
            for (j in 0 until avisos.length()) {
                Text(avisos.optString(j), style = estilo(Tipo.nota), color = Paleta.cautela, modifier = Modifier.padding(top = Espaco.xs))
            }
        }
    }
    val mais = c.optInt("mais")
    if (mais > 0) Text(t("Depois destas, mais %lld na confirmação seguinte.", mais), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
    c.opcional("aceitePreco")?.let { Aceite(aceitePreco, it, habilitado = habilitado, aoMudar = aoMarcarPreco) }
    c.opcional("aceiteDuas")?.let { Aceite(aceiteDuas, it, habilitado = habilitado, aoMudar = aoMarcarDuas) }
    ListaDoLote(t("Não entram agora"), c.optJSONArray("deFora"))
}

@Composable
private fun ColumnScope.EnvioDoLote(e: JSONObject) {
    val feitas = e.optInt("feitas")
    val total = maxOf(e.optInt("total"), 1)
    // A barra do andamento: o trilho e o acento, sem cor nova.
    Box(Modifier.fillMaxWidth().height(6.dp).clip(CircleShape).background(Paleta.trilho)) {
        Box(Modifier.fillMaxWidth(feitas.coerceIn(0, total).toFloat() / total).fillMaxHeight().clip(CircleShape).background(Paleta.acento))
    }
    Text(t("%lld de %lld", feitas, e.optInt("total")), style = estilo(Tipo.corpo), color = Paleta.tintaSuave)
    ListaDoLote(t("Ordens"), e.optJSONArray("linhas"))
}

@Composable
private fun ColumnScope.ResumoDoLote(r: JSONObject) {
    ListaDoLote(t("Criadas"), r.optJSONArray("criadas"))
    ListaDoLote(t("Recusadas"), r.optJSONArray("recusadas"))
    ListaDoLote(t("Não enviadas"), r.optJSONArray("naoEnviadas"))
    if ((r.optJSONArray("recusadas")?.length() ?: 0) > 0 || (r.optJSONArray("naoEnviadas")?.length() ?: 0) > 0) {
        // Correcao I (14/12/2026): nem toda linha daqui tem a antiga cancelada (as que sairam do lote, as gemeas sem antiga).
        Text(t("Cada linha diz o que aconteceu com a ordem antiga. Onde ela já foi cancelada, o app pergunta de novo se quer criar a nova; nada é criado sem você."),
             style = estilo(Tipo.nota), color = Paleta.tintaSuave)
    }
}
