package app.escalibur.wallet.ui.trocar

import app.escalibur.wallet.ui.comp.MoedaQueVira
import app.escalibur.wallet.ui.comp.IndicadorDaTroca
import androidx.compose.ui.graphics.Color
import app.escalibur.wallet.ui.comp.OpcaoDoMenu
import app.escalibur.wallet.ui.comp.PilulaComMenu
import app.escalibur.wallet.ui.comp.Girando
import android.content.Intent
import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.nucleo.Eventos
import app.escalibur.wallet.nucleo.FalhaDoNucleo
import app.escalibur.wallet.ui.App
import app.escalibur.wallet.ui.Autorizacao
import app.escalibur.wallet.ui.Formato
import app.escalibur.wallet.ui.comp.BotaoPrimario
import app.escalibur.wallet.ui.comp.BotaoSecundario
import app.escalibur.wallet.ui.comp.BotaoTerciario
import app.escalibur.wallet.ui.comp.CabecalhoDeFolha
import app.escalibur.wallet.ui.comp.Faixa
import app.escalibur.wallet.ui.comp.Icone
import app.escalibur.wallet.ui.comp.Icones
import app.escalibur.wallet.ui.comp.LogoDaMoeda
import app.escalibur.wallet.ui.comp.Rodape
import app.escalibur.wallet.ui.comp.SeloDaRede
import app.escalibur.wallet.ui.comp.Segmentado
import app.escalibur.wallet.ui.comp.TipoDeFaixa
import app.escalibur.wallet.ui.enviar.PedidoDePassphrase
import app.escalibur.wallet.ui.objetos
import app.escalibur.wallet.ui.principal.Navegacao
import app.escalibur.wallet.ui.receber.opcional
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Altura
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Raio
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import app.escalibur.wallet.ui.textos
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject
import java.util.Date

// MARK: O modelo

class RetratoDaPonte(json: JSONObject) {
    val numero = json.getInt("numero")
    val moeda: String = json.getString("moeda")
    val pedePassphrase = json.getBoolean("pedePassphrase")
    /** A carteira com passphrase que esta versao nao confere: recusa antes da passphrase e do PIN. */
    val semConferencia = json.optBoolean("semConferencia")
    val nomeDaCarteira: String = json.getString("nomeDaCarteira")
    private val e = json.getJSONObject("ponte")

    class Moeda(val moeda: String, val simbolo: String, val coingecko: String?, val motivo: String?, val caminho: String, val saldo: String?)
    class Rota(val rota: String, val titulo: String)
    class LinhaDaPonte(j: JSONObject) {
        val id: String = j.getString("id")
        val valor: String = j.getString("valor")
        val titulo: String = j.getString("titulo")
        val detalhe: String = j.getString("detalhe")
        val feito: Boolean = j.getBoolean("feito")
        val chegou: Boolean = j.getBoolean("chegou")
        val de: RetratoDaTroca.Rede? = j.optJSONObject("de")?.let { RetratoDaTroca.Rede(it.getString("id"), it.getString("nome"), it.getString("coingecko")) }
        val para: RetratoDaTroca.Rede? = j.optJSONObject("para")?.let { RetratoDaTroca.Rede(it.getString("id"), it.getString("nome"), it.getString("coingecko")) }
        val deposito: String? = j.opcional("deposito")
        val nomeDoDeposito: String? = j.opcional("nomeDoDeposito")
        val entrega: String? = j.opcional("entrega")
        val nomeDaEntrega: String? = j.opcional("nomeDaEntrega")
        val vende: AtivoDaTroca? = j.optJSONObject("vende")?.let(::AtivoDaTroca)
        val chega: AtivoDaTroca? = j.optJSONObject("chega")?.let(::AtivoDaTroca)
        /** O botao do resgate do CCTP ("Resgatar na Base"): a entrega da Circle falhou, na carteira da ponte que assina. */
        val resgatar: String? = j.opcional("resgatar")
        /** Terminada (chegou, devolvida, falhou ou nao saiu): o "Tirar da lista". */
        val removivel: Boolean = j.optBoolean("removivel")
        /** Nao fecha sozinha (deposito sem confirmacao, cunhagem sem conferir): "Parar de acompanhar", com confirmacao (19/12/2026). */
        val parar: Boolean = j.optBoolean("parar")
        /** O texto da confirmacao: no CCTP, nao parar sem o USDC na conta, porque o resgate sai deste registro (re-auditoria, N2). */
        val textoDaParada: String? = j.opcional("textoDaParada")
        /** Parada pelo dono: so em "Mostrar pontes paradas", com "Voltar a acompanhar" (N2). */
        val parada: Boolean = j.optBoolean("parada")
    }

    /** O resgate do CCTP em curso (19/12/2026). */
    class Resgate(j: JSONObject) {
        val registro: String = j.getString("registro")
        val etapa: String = j.getString("etapa")
        val revisao: RetratoDaTroca.Revisao? = j.optJSONObject("revisao")?.let { RetratoDaTroca.Revisao(it) }
        val falha: String? = j.opcional("falha")
        val detalhe: String? = j.opcional("detalhe")
    }

    private fun rede(j: JSONObject) = RetratoDaTroca.Rede(j.getString("id"), j.getString("nome"), j.getString("coingecko"))

    val observa: Boolean = e.getBoolean("observa")
    val redesDe: List<RetratoDaTroca.Rede> = e.getJSONArray("redesDe").objetos().map(::rede)
    val redesPara: List<RetratoDaTroca.Rede> = e.getJSONArray("redesPara").objetos().map(::rede)
    val de: RetratoDaTroca.Rede = rede(e.getJSONObject("de"))
    val para: RetratoDaTroca.Rede = rede(e.getJSONObject("para"))
    val podeInverter: Boolean = e.getBoolean("podeInverter")
    val vende: AtivoDaTroca? = e.optJSONObject("vende")?.let(::AtivoDaTroca)
    val chega: AtivoDaTroca? = e.optJSONObject("chega")?.let(::AtivoDaTroca)
    val moedas: List<Moeda> = e.getJSONArray("moedas").objetos().map {
        Moeda(it.getString("moeda"), it.getString("simbolo"), it.opcional("coingecko"), it.opcional("motivo"), it.getString("caminho"), it.opcional("saldo"))
    }
    val valor: String = e.getString("valor")
    val versaoDoValor: Int = e.getInt("versaoDoValor")
    val emMoedaQueSai: Double? = e.duplo("emMoedaQueSai")
    val emMoedaQueChega: Double? = e.duplo("emMoedaQueChega")
    val chegaTexto: String = e.getString("chegaTexto")
    val saldo: String? = e.opcional("saldo")
    /** Antes da primeira leitura das ordens desta carteira: a linha do saldo leva o indicador girando. */
    val lendoOrdens: Boolean = e.optBoolean("lendoOrdens")
    /** Pentest de 15/12/2026, M3: as ordens da rede de saida sem leitura ha 20 s ou mais: a nota acima do botao. */
    val notaDasOrdens: String? = e.opcional("notaDasOrdens")
    val temSaldo: Boolean = e.getBoolean("temSaldo")
    val passou: Boolean = e.getBoolean("passou")
    val chave: String = e.getString("chave")
    val podeCotar: Boolean = e.getBoolean("podeCotar")
    val cotando: Boolean = e.getBoolean("cotando")
    val rotas: List<Rota> = e.getJSONArray("rotas").objetos().map { Rota(it.getString("rota"), it.getString("titulo")) }
    val rota: String? = e.opcional("rota")
    val detalhes: List<String> = e.getJSONArray("detalhes").textos()
    val nota: String? = e.opcional("nota")
    val erro: String? = e.opcional("erro")
    val botao: String = e.getString("botao")
    val botaoLigado: Boolean = e.getBoolean("botaoLigado")
    val etapa: String = e.getString("etapa")
    val revisao: RetratoDaTroca.Revisao? = e.optJSONObject("revisao")?.let { RetratoDaTroca.Revisao(it) }
    val falhaDaMontagem: String? = e.opcional("falhaDaMontagem")
    /** A revisao esta conferindo se a transacao anterior da conta ja confirmou: o texto da espera muda. */
    val conferindoFila: Boolean = e.optBoolean("conferindoFila")
    val valorEmMoeda: Double? = e.duplo("valorEmMoeda")
    val detalheIncerto: String? = e.opcional("detalheIncerto")
    val registro: LinhaDaPonte? = e.optJSONObject("registro")?.let(::LinhaDaPonte)
    val pontes: List<LinhaDaPonte> = e.getJSONArray("pontes").objetos().map(::LinhaDaPonte)
    /** As pontes paradas pelo dono (re-auditoria de 19/12/2026, N2), atras de "Mostrar pontes paradas". */
    val paradas: List<LinhaDaPonte> = e.optJSONArray("paradas")?.objetos()?.map(::LinhaDaPonte) ?: emptyList()
    val emCurso: Boolean = e.getBoolean("emCurso")
    val resgate: Resgate? = e.optJSONObject("resgate")?.let(::Resgate)
}

/** A ponte da aba Trocar: o estado fica no nucleo; a aba que sai e volta pega o mesmo retrato. */
object ControleDaPonte {
    var retrato by mutableStateOf<RetratoDaPonte?>(null)
        private set
    var trabalhando by mutableStateOf(false)

    fun aplicar(json: JSONObject) {
        val novo = runCatching { RetratoDaPonte(json) }.getOrNull() ?: return
        val atual = retrato
        if (atual != null && novo.numero <= atual.numero) return
        retrato = novo
    }

    private val fila = Mutex()
    private val longas = setOf("ponte.cotar", "ponte.revisar", "ponte.remontar", "ponte.retransmitir", "ponte.atualizar", "ponte.resgate.montar")
    private val escopo = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    suspend fun chamar(metodo: String, corpo: JSONObject = JSONObject()): Boolean = try {
        // A revisao so parte depois das mudancas do formulario que ainda estao na fila: congela o pedido que a tela mostra.
        if (metodo == "ponte.revisar") fila.withLock { }
        // A chamada e a aplicacao da resposta nao sao canceladas com a etapa que pediu (17/12/2026, Play 1016); o numero deixa
        // de fora o retrato mais velho.
        withContext(NonCancellable) {
            val resposta = if (metodo in longas) Api.objeto(metodo, corpo) else fila.withLock { Api.objeto(metodo, corpo) }
            aplicar(resposta)
        }
        true
    } catch (erro: FalhaDoNucleo) {
        false
    }

    fun definir(mudanca: JSONObject) {
        escopo.launch { chamar("ponte.definir", mudanca) }
    }

    suspend fun trabalhar(metodo: String, corpo: JSONObject = JSONObject()): Boolean {
        trabalhando = true
        try {
            return chamar(metodo, corpo)
        } finally {
            trabalhando = false
        }
    }
}

// MARK: O formulario

/** A ponte: levar a mesma moeda da sua conta numa rede para a sua conta em outra. */
@Composable
fun ColumnScope.FormularioDaPonte() {
    val controle = ControleDaPonte
    val dono = LocalLifecycleOwner.current
    val carteira = App.estado.carteira?.id
    var escolhendo by remember { mutableStateOf<String?>(null) }
    var aberta by remember { mutableStateOf<RetratoDaPonte.LinhaDaPonte?>(null) }
    var mostrarParadas by remember { mutableStateOf(false) }
    // "Tentar de novo" depois de uma cotacao que falhou: cota a mesma chave de novo.
    var tentativa by remember { mutableStateOf(0) }
    val escopo = rememberCoroutineScope()
    LaunchedEffect(carteira) { controle.chamar("ponte.estado") }
    LaunchedEffect(Unit) {
        Eventos.eventos.filter { it.nome == "ponte" }.collect { evento -> runCatching { controle.aplicar(JSONObject(evento.json)) } }
    }
    val r = controle.retrato ?: return
    // A cotacao de cada pedido novo, depois de 400 ms. Vale 60 s: a revisao cota de novo.
    LaunchedEffect(r.chave, r.podeCotar, r.etapa, tentativa) {
        if (!r.podeCotar || r.etapa != "formulario") return@LaunchedEffect
        delay(400)
        controle.chamar("ponte.cotar", JSONObject().put("chave", r.chave))
    }
    // As pontes em curso: o andamento a cada 6 s, so com a aba na tela e o app na frente.
    LaunchedEffect(r.emCurso, carteira) {
        if (!r.emCurso) return@LaunchedEffect
        dono.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            while (true) {
                controle.chamar("ponte.atualizar")
                delay(6_000)
            }
        }
    }
    var valor by remember { mutableStateOf(r.valor) }
    LaunchedEffect(r.versaoDoValor) { valor = r.valor }
    fun mudar(mudanca: JSONObject) = controle.definir(mudanca)

    // De e Para em colunas de largura igual: o botao de inverter fica parado no meio.
    Row(Modifier.fillMaxWidth().padding(top = Espaco.md), verticalAlignment = Alignment.Bottom, horizontalArrangement = Arrangement.spacedBy(Espaco.xs)) {
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(t("De"), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
            PilulaComMenu(r.de.nome, { SeloDaRede(r.de.id, r.de.coingecko, 20.dp, Color.Transparent) },
                          r.redesDe.map { x -> OpcaoDoMenu(x.id, x.nome) { SeloDaRede(x.id, x.coingecko, 28.dp, Color.Transparent) } },
                          r.de.id, descricao = t("Rede: %@", r.de.nome)) { mudar(JSONObject().put("de", it)) }
        }
        Box(Modifier.size(36.dp).clip(CircleShape).background(Paleta.trilho).clickable(enabled = r.podeInverter) { mudar(JSONObject().put("inverter", true)) },
            contentAlignment = Alignment.Center) {
            Icone(Icones.trocar, if (r.podeInverter) Paleta.tinta else Paleta.tintaMorta, tamanho = 15.dp, descricao = t("Inverter redes"))
        }
        Column(Modifier.weight(1f), horizontalAlignment = Alignment.End, verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(t("Para"), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
            PilulaComMenu(r.para.nome, { SeloDaRede(r.para.id, r.para.coingecko, 20.dp, Color.Transparent) },
                          r.redesPara.map { x -> OpcaoDoMenu(x.id, x.nome) { SeloDaRede(x.id, x.coingecko, 28.dp, Color.Transparent) } },
                          r.para.id, descricao = t("Rede: %@", r.para.nome)) { mudar(JSONObject().put("para", it)) }
        }
    }
    Column(Modifier.padding(top = Espaco.md), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        CaixaDeValor(
            t("Você envia"), r.vende, valor, "0", r.saldo, r.emMoedaQueSai?.let { t("≈ %@", Formato.valor(it, r.moeda)) }, r.passou,
            carregando = false, calculado = false,
            aoDigitar = {
                valor = it
                mudar(JSONObject().put("valor", it))
            },
            aoEscolher = { escolhendo = "moeda" },
            aoFracao = if (r.temSaldo) ({ mudar(JSONObject().put("fracao", it)) }) else null,
            lendoOrdens = r.lendoOrdens,
        )
        CaixaDeValor(
            t("Chega na %@", r.para.nome), r.chega, r.chegaTexto, "0", null, r.emMoedaQueChega?.let { t("≈ %@", Formato.valor(it, r.moeda)) }, false,
            carregando = r.cotando && r.chegaTexto.isEmpty(), calculado = true, aoDigitar = {}, aoEscolher = { escolhendo = "moeda" }, aoFracao = null,
            editavel = false,
        )
    }
    if (r.rotas.size > 1) {
        Segmentado(r.rotas.map { it.rota to it.titulo }, r.rota ?: r.rotas.first().rota, Modifier.fillMaxWidth().padding(top = Espaco.md)) {
            mudar(JSONObject().put("rota", it))
        }
    }
    Column(Modifier.padding(top = Espaco.lg), verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
        when {
            r.detalhes.isNotEmpty() -> r.detalhes.forEachIndexed { indice, linha ->
                // A primeira linha diz por onde vai: com o logo de quem leva (Circle, Across ou a USDT0 da Tether).
                val provedor = r.rota?.let { if (it.startsWith("cctp")) "Circle" else if (it == "usdt0") "USDT0" else "Across" }
                if (indice == 0 && provedor != null) {
                    Row(horizontalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                        LogoDoProvedor(provedor, 18.dp, Modifier.padding(top = 1.dp))
                        Text(linha, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                    }
                } else Text(linha, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
            }
            r.erro != null -> {
                // c-221 (pedido do dono): o aviso neutro da cotacao (a que falhou, o abaixo do minimo) sem fundo nem borda.
                Faixa(TipoDeFaixa.neutra, r.erro, semFundo = true)
                BotaoTerciario(t("Tentar de novo"), Modifier.fillMaxWidth()) { tentativa += 1 }
            }
            r.nota != null -> Text(r.nota, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
        }
    }
    if (r.pontes.isNotEmpty() || r.paradas.isNotEmpty()) {
        Column(Modifier.padding(top = Espaco.lg), verticalArrangement = Arrangement.spacedBy(Espaco.sm)) {
            Text(t("Suas pontes"), style = estilo(Tipo.linha), color = Paleta.tinta)
            for (ponte in r.pontes) LinhaDaPonte(ponte) { aberta = ponte }
            if (r.paradas.isNotEmpty()) {
                Text(
                    if (mostrarParadas) t("Esconder pontes paradas") else t("Mostrar pontes paradas"),
                    style = estilo(Tipo.nota), color = Paleta.acento,
                    modifier = Modifier.clickable { mostrarParadas = !mostrarParadas }.padding(vertical = Espaco.xs),
                )
                if (mostrarParadas) for (ponte in r.paradas) LinhaDaPonte(ponte) { aberta = ponte }
            }
        }
    }

    when (escolhendo) {
        "moeda" -> FolhaDeMoedas(r, aoFechar = { escolhendo = null }) { mudar(JSONObject().put("moeda", it)) }
    }
    aberta?.let { linha ->
        // O painel aberto: a busca da cunhagem do CCTP nao espera o intervalo dela, e a leitura vem ja (N4).
        LaunchedEffect(linha.id) {
            controle.chamar("ponte.painel", JSONObject().put("id", linha.id))
            controle.chamar("ponte.atualizar")
        }
        Folha("", { aberta = null }) { _ ->
            val atual = r.pontes.firstOrNull { it.id == linha.id } ?: r.paradas.firstOrNull { it.id == linha.id } ?: linha
            Column(Modifier.padding(horizontal = Espaco.margem).padding(bottom = Espaco.lg)) {
                PainelDaPonte(
                    atual, aoResgatar = { aberta = null },
                    aoTirar = {
                        escopo.launch {
                            controle.chamar("ponte.esquecer", JSONObject().put("id", atual.id))
                            aberta = null
                        }
                    },
                    aoParar = {
                        escopo.launch {
                            controle.chamar("ponte.parar", JSONObject().put("id", atual.id))
                            aberta = null
                        }
                    },
                    aoRetomar = {
                        escopo.launch {
                            controle.chamar("ponte.retomar", JSONObject().put("id", atual.id))
                            controle.chamar("ponte.atualizar")
                        }
                    },
                )
            }
        }
    }
}

/** O botao da ponte: revisar, ou receber quando nao ha saldo do que se envia. */
@Composable
fun RodapeDaPonte() {
    val r = ControleDaPonte.retrato ?: return
    Rodape {
        // Pentest de 15/12/2026, M3 (como no iOS): a leitura das ordens da rede de saida falha ha 20 s ou mais: o botao ja
        // liga, e a nota diz que as ordens abertas nao foram lidas (o livre pode nao descontar todas).
        r.notaDasOrdens?.let {
            Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave, textAlign = TextAlign.Center,
                modifier = Modifier.fillMaxWidth().padding(bottom = Espaco.xs))
        }
        BotaoPrimario(r.botao, ligado = r.botaoLigado && !r.observa, carregando = r.cotando && r.chegaTexto.isEmpty() && r.podeCotar) {
            Navegacao.cobrir { RevisaoDaPonte() }
        }
    }
}

@Composable
private fun LinhaDaPonte(ponte: RetratoDaPonte.LinhaDaPonte, acao: () -> Unit) {
    Row(
        Modifier.fillMaxWidth().clip(RoundedCornerShape(Raio.cartao)).background(Paleta.corpo).clickable(onClick = acao).padding(Espaco.sm),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
    ) {
        Box(Modifier.width(42.dp)) {
            ponte.de?.let { SeloDaRede(it.id, it.coingecko, 24.dp, Paleta.corpo) }
            ponte.para?.let { SeloDaRede(it.id, it.coingecko, 24.dp, Paleta.corpo, Modifier.offset(x = 18.dp)) }
        }
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(ponte.valor, style = estilo(Tipo.linha), color = Paleta.tinta)
            Text(ponte.titulo, style = estilo(Tipo.nota), color = if (ponte.chegou) Paleta.alta else Paleta.tintaSuave)
        }
        if (!ponte.feito) Girando(Paleta.acento, 18.dp)
    }
}

/**
 * O andamento de uma ponte, tudo centralizado (pedido do dono, 27/10/2026): as duas moedas com o que
 * esta acontecendo no meio, o titulo, o texto e os links do deposito e da entrega.
 */
@Composable
private fun PainelDaPonte(
    ponte: RetratoDaPonte.LinhaDaPonte, aoResgatar: (() -> Unit)? = null, aoTirar: (() -> Unit)? = null,
    aoParar: (() -> Unit)? = null, aoRetomar: (() -> Unit)? = null,
) {
    var confirmandoParada by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
        FiguraDaPonte(ponte)
        Text(ponte.titulo, style = estilo(Tipo.titulo), color = Paleta.tinta, textAlign = TextAlign.Center, modifier = Modifier.padding(top = Espaco.lg))
        Text(ponte.detalhe, style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center, modifier = Modifier.padding(top = Espaco.xs))
        Row(Modifier.padding(top = Espaco.md), horizontalArrangement = Arrangement.spacedBy(Espaco.lg)) {
            ponte.deposito?.let { LinkDaPonte(t("Depósito no %@", ponte.nomeDoDeposito ?: ""), it) }
            ponte.entrega?.let { LinkDaPonte(t("Entrega no %@", ponte.nomeDaEntrega ?: ""), it) }
        }
        // O resgate do CCTP: a entrega da Circle falhou; a tela do resgate monta, mostra e assina (19/12/2026).
        ponte.resgatar?.let { titulo ->
            BotaoPrimario(titulo, Modifier.padding(top = Espaco.lg)) {
                aoResgatar?.invoke()
                Navegacao.cobrir { ResgateDaPonte(ponte.id) }
            }
        }
        if (aoTirar != null && ponte.removivel) {
            BotaoTerciario(t("Tirar da lista"), Modifier.fillMaxWidth().padding(top = Espaco.md)) { aoTirar() }
        }
        // A ponte que nao fecha sozinha: so com a confirmacao do dono, que diz que o acompanhamento para (19/12/2026, L8). O
        // registro fica, parado, e volta com "Voltar a acompanhar" (re-auditoria, N2).
        if (aoParar != null && ponte.parar) {
            BotaoTerciario(t("Parar de acompanhar"), Modifier.fillMaxWidth().padding(top = Espaco.md)) { confirmandoParada = true }
        }
        if (aoRetomar != null && ponte.parada) {
            BotaoPrimario(t("Voltar a acompanhar"), Modifier.padding(top = Espaco.lg)) { aoRetomar() }
        }
    }
    if (confirmandoParada && aoParar != null) {
        app.escalibur.wallet.ui.comp.Confirmacao(
            titulo = t("Parar de acompanhar esta ponte?"),
            mensagem = ponte.textoDaParada ?: "",
            tituloDaAcao = t("Parar de acompanhar"),
            aoConfirmar = {
                confirmandoParada = false
                aoParar()
            },
            aoCancelar = { confirmandoParada = false },
        )
    }
}

/** Em curso, o cometa entre as moedas; chegou, a moeda de destino virando com o visto; sem entrega, o arco parado e o destino apagado. */
@Composable
private fun FiguraDaPonte(ponte: RetratoDaPonte.LinhaDaPonte) {
    when {
        ponte.chegou -> MoedaQueVira({ LogoDaMoeda(ponte.chega?.coingecko, ponte.chega?.simbolo ?: "", 80.dp, rede = ponte.chega?.rede,
                                                   redeCoingecko = ponte.chega?.redeCoingecko, anel = Paleta.corpo) })
        else -> IndicadorDaTroca({ LogoDaPonte(ponte.vende) }, { LogoDaPonte(ponte.chega) }, cancelando = ponte.feito, parado = ponte.feito)
    }
}

@Composable
private fun LogoDaPonte(ativo: AtivoDaTroca?) {
    LogoDaMoeda(ativo?.coingecko, ativo?.simbolo ?: "", 56.dp, rede = ativo?.rede, redeCoingecko = ativo?.redeCoingecko)
}

@Composable
private fun LinkDaPonte(texto: String, url: String) {
    val contexto = LocalContext.current
    Row(Modifier.clickable { runCatching { contexto.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) } },
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(texto, style = estilo(Tipo.nota), color = Paleta.tinta)
        Icone(Icones.setaDiagonal, Paleta.tinta, tamanho = 12.dp)
    }
}

@Composable
private fun FolhaDeMoedas(r: RetratoDaPonte, aoFechar: () -> Unit, aoEscolher: (String) -> Unit) {
    Folha(t("Moeda"), aoFechar) { fechar ->
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = Espaco.margem).padding(bottom = Espaco.md),
               verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
            Text(t("Da %@ para a %@", r.de.nome, r.para.nome), style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.padding(bottom = Espaco.xs))
            for (moeda in r.moedas) {
                val livre = moeda.motivo == null
                Row(
                    Modifier.fillMaxWidth().clip(RoundedCornerShape(Raio.cartao)).background(Paleta.trilho)
                        .clickable(enabled = livre) { fechar { aoEscolher(moeda.moeda) } }.padding(Espaco.sm).alpha(if (livre) 1f else 0.5f),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
                ) {
                    LogoDaMoeda(moeda.coingecko, moeda.simbolo, 40.dp, rede = r.de.id, redeCoingecko = r.de.coingecko, anel = Paleta.trilho)
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(moeda.simbolo, style = estilo(Tipo.linha), color = Paleta.tinta)
                        Text(moeda.motivo ?: moeda.caminho, style = estilo(Tipo.nota), color = if (livre) Paleta.tintaSuave else Paleta.tintaApagada)
                    }
                    moeda.saldo?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave) }
                    if (moeda.simbolo == r.vende?.simbolo) Icone(Icones.visto, Paleta.acento, tamanho = 15.dp)
                }
            }
        }
    }
}

// MARK: A revisao

/** Revisar a ponte, assinar e acompanhar ate chegar. A tela mostra o plano conferido, nunca a cotacao da API. */
@Composable
fun RevisaoDaPonte() {
    val controle = ControleDaPonte
    val escopo = rememberCoroutineScope()
    val contexto = LocalContext.current
    var pediu by remember { mutableStateOf(false) }
    var erro by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(Unit) {
        controle.trabalhar("ponte.revisar")
        pediu = true
    }
    val r = controle.retrato
    val etapa = r?.etapa ?: "formulario"
    LaunchedEffect(pediu, etapa) { if (pediu && etapa == "formulario") Navegacao.fechar() }
    // Enviada: o andamento a cada 6 s ate chegar.
    LaunchedEffect(etapa) {
        if (etapa != "enviada" && etapa != "incerta") return@LaunchedEffect
        runCatching { Api.objeto("saldos.atualizar", JSONObject().put("forcar", true)) }
        while (controle.retrato?.registro?.feito == false) {
            controle.chamar("ponte.atualizar")
            delay(6_000)
        }
    }
    // A rede de seguranca (17/12/2026, Play 1016): ninguem mais espera a resposta da assinatura e a etapa ainda e "enviando":
    // o estado vem do nucleo, de 3 em 3 s, ate sair dela.
    LaunchedEffect(etapa, controle.trabalhando) {
        if (etapa != "enviando" || controle.trabalhando) return@LaunchedEffect
        while (controle.retrato?.etapa == "enviando") {
            delay(3_000)
            controle.chamar("ponte.estado")
        }
    }
    val transmitindo = etapa == "enviando"
    // Transmitindo, ou com a assinatura em curso (`trabalhando`): a tela nao fecha.
    val presa = transmitindo || controle.trabalhando
    fun fechar() {
        if (presa) return
        escopo.launch {
            controle.chamar("ponte.fechar")
            // O nucleo recusa fechar no meio da transmissao (o retrato nao volta ao formulario): a tela fica.
            if (controle.retrato?.etapa != "formulario") return@launch
            Navegacao.fechar()
        }
    }
    // Sempre ligado: desligado, o gesto de voltar caia no da raiz e fechava a tela no meio da transmissao (pentest final
    // de 07/12/2026). Preso, o voltar nao faz nada.
    BackHandler(enabled = true) { fechar() }
    Column(Modifier.fillMaxSize().background(Paleta.vazio).statusBarsPadding().navigationBarsPadding()) {
        CabecalhoDeFolha("", if (presa) null else ({ fechar() }))
        Column(Modifier.weight(1f).fillMaxWidth().padding(horizontal = Espaco.margem).padding(bottom = Espaco.xs)) {
            if (r == null) return@Column
            when (etapa) {
                "formulario", "montando" -> {
                    val falha = r.falhaDaMontagem
                    if (falha != null) {
                        Text(t("A ponte não foi montada"), style = estilo(Tipo.titulo), color = Paleta.tinta)
                        Faixa(TipoDeFaixa.falha, falha, Modifier.padding(top = Espaco.md))
                        Spacer(Modifier.weight(1f))
                        BotaoPrimario(t("Tentar de novo"), carregando = controle.trabalhando) { escopo.launch { controle.trabalhar("ponte.remontar") } }
                    } else {
                        // A fila de nonces segurando: a revisao confere sozinha e segue quando a conta solta (como no envio).
                        EsperaDaPonte(r, null, if (r.conferindoFila) t("Conferindo se a transação anterior já confirmou.")
                                               else t("Cotando de novo, conferindo os contratos nas duas redes e simulando antes de mostrar."))
                    }
                }
                "revisao" -> {
                    val revisao = r.revisao ?: return@Column
                    Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(top = Espaco.md, bottom = Espaco.lg)) {
                        DirecaoDaPonte(r, revisao.sai, revisao.entra)
                        Text(revisao.titulo, style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(top = Espaco.lg))
                        r.valorEmMoeda?.let {
                            Text(t("cerca de %@", Formato.valor(it, r.moeda)), style = estilo(Tipo.corpo), color = Paleta.tintaSuave, modifier = Modifier.padding(top = 2.dp))
                        }
                        if (revisao.enderecos.isNotEmpty()) Enderecos(revisao.enderecos, Modifier.padding(top = Espaco.lg))
                        Column(Modifier.padding(top = Espaco.lg), verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                            for ((rotulo, valor) in revisao.linhas) {
                                Row(horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                                    Text(rotulo, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                                    Text(valor, style = estilo(Tipo.nota), color = Paleta.tinta, textAlign = TextAlign.End, modifier = Modifier.weight(1f))
                                }
                            }
                        }
                        for (aviso in revisao.avisos) Faixa(TipoDeFaixa.cautela, aviso, Modifier.padding(top = Espaco.sm))
                        app.escalibur.wallet.ui.ajustes.BotaoDeRemoverContrato(revisao.removerContrato, Modifier.padding(top = Espaco.xs))
                        (erro ?: revisao.erro)?.let { Faixa(TipoDeFaixa.falha, it, Modifier.padding(top = Espaco.md)) }
                    }
                    BotaoPrimario(t("Confirmar ponte"), Modifier.padding(top = Espaco.sm), carregando = controle.trabalhando) {
                        escopo.launch {
                            erro = null
                            erro = assinarPonte(r, revisao.titulo)
                        }
                    }
                }
                "enviando" -> EsperaDaPonte(r, t("Enviando para a ponte"), t("Não feche o app até terminar."))
                "enviada" -> {
                    Spacer(Modifier.weight(1f))
                    r.registro?.let { PainelDaPonte(it) }
                    Spacer(Modifier.weight(1f))
                    BotaoPrimario(t("Concluir"), Modifier.padding(top = Espaco.sm)) { fechar() }
                }
                "incerta" -> {
                    Spacer(Modifier.weight(1f))
                    Icone(Icones.pergunta, Paleta.cautela, tamanho = 44.dp)
                    Text(t("Não deu para confirmar o depósito"), style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(top = Espaco.md))
                    Text(t("A resposta não veio com certeza, e o que foi assinado pode já estar a caminho. Não monte de novo: enviar de novo usa os mesmos dados e não paga duas vezes. Confira na Atividade antes de qualquer outra operação."),
                         style = estilo(Tipo.corpo), color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.xs))
                    r.detalheIncerto?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaApagada, modifier = Modifier.padding(top = Espaco.sm)) }
                    Spacer(Modifier.weight(1f))
                    r.registro?.deposito?.let { url ->
                        BotaoSecundario(t("Procurar no %@", r.registro.nomeDoDeposito ?: "")) {
                            runCatching { contexto.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
                        }
                    }
                    BotaoPrimario(t("Enviar de novo"), Modifier.padding(top = Espaco.sm), carregando = controle.trabalhando) {
                        escopo.launch { controle.trabalhar("ponte.retransmitir") }
                    }
                    BotaoTerciario(t("Fechar e acompanhar na Atividade"), Modifier.fillMaxWidth()) { fechar() }
                }
            }
        }
    }
}

@Composable
private fun ColumnScope.EsperaDaPonte(r: RetratoDaPonte, titulo: String?, texto: String) {
    Spacer(Modifier.weight(1f))
    Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
        IndicadorDaTroca({ LogoDaPonte(r.vende) }, { LogoDaPonte(r.chega) })
    }
    if (titulo != null) Text(titulo, style = estilo(Tipo.titulo), color = Paleta.tinta, textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth().padding(top = Espaco.lg))
    Text(texto, style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center,
         modifier = Modifier.fillMaxWidth().padding(top = if (titulo == null) Espaco.lg else Espaco.xs))
    Spacer(Modifier.weight(1f))
}

@Composable
private fun DirecaoDaPonte(r: RetratoDaPonte, sai: String?, entra: String?) {
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.Top) {
        for ((indice, par) in listOf(r.vende to sai, r.chega to entra).withIndex()) {
            val (ativo, quantia) = par
            if (indice == 1) {
                Box(Modifier.width(36.dp).heightIn(min = 52.dp), contentAlignment = Alignment.Center) {
                    if (sai == null && entra == null) Girando(Paleta.tintaSuave, 20.dp)
                    else Icone(Icones.avancar, Paleta.tintaSuave, tamanho = 18.dp)
                }
            }
            Column(Modifier.weight(1f), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                LogoDaMoeda(ativo?.coingecko, ativo?.simbolo ?: "", 52.dp, rede = ativo?.rede, redeCoingecko = ativo?.redeCoingecko)
                if (quantia != null) Text(quantia, style = estilo(Tipo.nota), color = Paleta.tinta, textAlign = TextAlign.Center, maxLines = 2)
            }
        }
    }
}

/** Assina e transmite a ponte. A carteira com passphrase pede ela antes da biometria ou do PIN. */
private suspend fun assinarPonte(r: RetratoDaPonte, motivo: String): String? {
    val controle = ControleDaPonte
    if (r.semConferencia) return t("Esta versão do app não consegue conferir a passphrase desta carteira, e ela não assina aqui. As palavras com a passphrase continuam abrindo a carteira em qualquer carteira BIP-39.")
    var passphrase: PedidoDePassphrase.Resposta? = null
    if (r.pedePassphrase) passphrase = PedidoDePassphrase.pedir(r.nomeDaCarteira) ?: return null
    controle.trabalhando = true
    try {
        // A passphrase vai para o nucleo antes do PIN, num buffer seguro dele, e a daqui sai zerada ja: assinar e transmitir
        // estao na mesma chamada, e a copia daqui vivia ate o fim da transmissao (05/11/2026). Entregue com o app ja no
        // fundo, ela sai e nada segue: o PIN abriria no fundo.
        passphrase?.let { Api.comSegredo("passphrase.entregar", JSONObject(), it.bytes) }
        if (passphrase != null && !app.escalibur.wallet.ui.Ciclo.primeiroPlano) return null
        Autorizacao.tentando(motivo) { credencial ->
            val corpo = JSONObject().put("credencial", credencial.json())
            passphrase?.folga?.let { corpo.put("folga", it) }
            // Play 1016 (17/12/2026): o "enviando" tira a revisao (e o escopo que lancou esta chamada) da composicao, e a
            // resposta caia com o cancelamento. A chamada e a aplicacao do retrato final nao sao canceladas.
            withContext(NonCancellable) { controle.aplicar(Api.comSegredo("ponte.assinar", corpo, *credencial.partes())) }
        }
        return null
    } catch (falha: FalhaDoNucleo) {
        controle.chamar("ponte.estado")
        return when (falha.codigo) {
            "passphrase.errada" -> t("A passphrase não confere. Nada foi assinado. Escreva igual ao que você anotou: maiúscula, acento e espaço contam.")
            "passphrase.espera" -> t("Muitas passphrases erradas. Tente de novo às %@.", Formato.relogio(Date(falha.dados.optDouble("ate", 0.0).toLong())))
            "envio.pedePassphrase" -> t("A folga da passphrase acabou. Toque de novo para enviar.")
            "envio.motor" -> falha.dados.optString("mensagem", "").ifEmpty { null } ?: t("A ponte não saiu. Nada foi debitado.")
            else -> Autorizacao.mensagemDeRecusa(falha) ?: t("A ponte não saiu. Nada foi debitado.")
        }
    } finally {
        passphrase?.bytes?.fill(0)
        if (passphrase != null) runCatching { app.escalibur.wallet.nucleo.Nucleo.chamar("passphrase.descartar", "{}") }
        controle.trabalhando = false
    }
}

// MARK: O resgate do CCTP (19/12/2026)

/**
 * O resgate de uma ponte do CCTP cuja entrega a Circle deu como falha: uma transacao na rede de destino que cunha na conta do
 * dono o USDC ja queimado na origem. O nucleo monta e confere tudo (a mensagem e a da queima gravada, o nonce dela ainda nao
 * foi usado, o contrato e o da lista do app, ha gas, a simulacao em duas fontes); a tela mostra o plano conferido e assina
 * como a ponte.
 */
@Composable
fun ResgateDaPonte(id: String) {
    val controle = ControleDaPonte
    val escopo = rememberCoroutineScope()
    var erro by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(Unit) { controle.trabalhar("ponte.resgate.montar", JSONObject().put("id", id)) }
    val r = controle.retrato
    val resgate = r?.resgate?.takeIf { it.registro == id }
    val etapa = resgate?.etapa ?: "montando"
    // A rede de seguranca da ponte: ninguem mais espera a resposta da assinatura e a etapa ainda e "enviando".
    LaunchedEffect(etapa, controle.trabalhando) {
        if (etapa != "enviando" || controle.trabalhando) return@LaunchedEffect
        while (controle.retrato?.resgate?.etapa == "enviando") {
            delay(3_000)
            controle.chamar("ponte.estado")
        }
    }
    val presa = etapa == "enviando" || controle.trabalhando
    fun fechar() {
        if (presa) return
        escopo.launch {
            controle.chamar("ponte.resgate.fechar")
            controle.chamar("ponte.atualizar")
            Navegacao.fechar()
        }
    }
    BackHandler(enabled = true) { fechar() }
    Column(Modifier.fillMaxSize().background(Paleta.vazio).statusBarsPadding().navigationBarsPadding()) {
        CabecalhoDeFolha("", if (presa) null else ({ fechar() }))
        Column(Modifier.weight(1f).fillMaxWidth().padding(horizontal = Espaco.margem).padding(bottom = Espaco.xs)) {
            if (r == null) return@Column
            when (etapa) {
                "montando" -> {
                    val falha = resgate?.falha
                    if (falha != null) {
                        Text(t("O resgate não foi montado"), style = estilo(Tipo.titulo), color = Paleta.tinta)
                        Faixa(TipoDeFaixa.falha, falha, Modifier.padding(top = Espaco.md))
                        Spacer(Modifier.weight(1f))
                        BotaoPrimario(t("Tentar de novo"), carregando = controle.trabalhando) {
                            escopo.launch { controle.trabalhar("ponte.resgate.montar", JSONObject().put("id", id)) }
                        }
                    } else {
                        Spacer(Modifier.weight(1f))
                        Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) { Girando(Paleta.acento, 28.dp) }
                        Text(t("Lendo a mensagem da Circle, conferindo com a sua ponte e simulando o resgate antes de mostrar."),
                             style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center,
                             modifier = Modifier.fillMaxWidth().padding(top = Espaco.lg))
                        Spacer(Modifier.weight(1f))
                    }
                }
                "revisao" -> {
                    val revisao = resgate?.revisao ?: return@Column
                    Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(top = Espaco.md, bottom = Espaco.lg)) {
                        Text(revisao.titulo, style = estilo(Tipo.titulo), color = Paleta.tinta)
                        if (revisao.enderecos.isNotEmpty()) Enderecos(revisao.enderecos, Modifier.padding(top = Espaco.lg))
                        Column(Modifier.padding(top = Espaco.lg), verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                            for ((rotulo, valor) in revisao.linhas) {
                                Row(horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                                    Text(rotulo, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                                    Text(valor, style = estilo(Tipo.nota), color = Paleta.tinta, textAlign = TextAlign.End, modifier = Modifier.weight(1f))
                                }
                            }
                        }
                        for (aviso in revisao.avisos) Faixa(TipoDeFaixa.cautela, aviso, Modifier.padding(top = Espaco.sm))
                        (erro ?: revisao.erro)?.let { Faixa(TipoDeFaixa.falha, it, Modifier.padding(top = Espaco.md)) }
                    }
                    BotaoPrimario(t("Assinar o resgate"), Modifier.padding(top = Espaco.sm), carregando = controle.trabalhando) {
                        escopo.launch {
                            erro = null
                            erro = assinarResgate(r, revisao.titulo)
                        }
                    }
                }
                "enviando" -> {
                    Spacer(Modifier.weight(1f))
                    Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) { Girando(Paleta.acento, 28.dp) }
                    Text(t("Enviando o resgate"), style = estilo(Tipo.titulo), color = Paleta.tinta, textAlign = TextAlign.Center,
                         modifier = Modifier.fillMaxWidth().padding(top = Espaco.lg))
                    Text(t("Não feche o app até terminar."), style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center,
                         modifier = Modifier.fillMaxWidth().padding(top = Espaco.xs))
                    Spacer(Modifier.weight(1f))
                }
                "enviado" -> {
                    Spacer(Modifier.weight(1f))
                    Icone(Icones.visto, Paleta.alta, tamanho = 44.dp)
                    Text(t("O resgate foi enviado. A chegada é conferida na rede de destino."), style = estilo(Tipo.titulo), color = Paleta.tinta,
                         modifier = Modifier.padding(top = Espaco.md))
                    Spacer(Modifier.weight(1f))
                    BotaoPrimario(t("Concluir"), Modifier.padding(top = Espaco.sm)) { fechar() }
                }
                "incerto" -> {
                    Spacer(Modifier.weight(1f))
                    Icone(Icones.pergunta, Paleta.cautela, tamanho = 44.dp)
                    Text(t("Não deu para confirmar o resgate"), style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(top = Espaco.md))
                    Text(t("A resposta não veio com certeza, e o resgate pode já estar a caminho. A tela da ponte confere a chegada; se ele não entrou, o resgate volta a aparecer lá."),
                         style = estilo(Tipo.corpo), color = Paleta.tintaSuave, modifier = Modifier.padding(top = Espaco.xs))
                    resgate?.detalhe?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaApagada, modifier = Modifier.padding(top = Espaco.sm)) }
                    Spacer(Modifier.weight(1f))
                    BotaoPrimario(t("Concluir"), Modifier.padding(top = Espaco.sm)) { fechar() }
                }
            }
        }
    }
}

/** Assina e transmite o resgate, como a ponte: a carteira com passphrase pede ela antes da biometria ou do PIN. */
private suspend fun assinarResgate(r: RetratoDaPonte, motivo: String): String? {
    val controle = ControleDaPonte
    if (r.semConferencia) return t("Esta versão do app não consegue conferir a passphrase desta carteira, e ela não assina aqui. As palavras com a passphrase continuam abrindo a carteira em qualquer carteira BIP-39.")
    var passphrase: PedidoDePassphrase.Resposta? = null
    if (r.pedePassphrase) passphrase = PedidoDePassphrase.pedir(r.nomeDaCarteira) ?: return null
    controle.trabalhando = true
    try {
        passphrase?.let { Api.comSegredo("passphrase.entregar", JSONObject(), it.bytes) }
        if (passphrase != null && !app.escalibur.wallet.ui.Ciclo.primeiroPlano) return null
        Autorizacao.tentando(motivo) { credencial ->
            val corpo = JSONObject().put("credencial", credencial.json())
            passphrase?.folga?.let { corpo.put("folga", it) }
            withContext(NonCancellable) { controle.aplicar(Api.comSegredo("ponte.resgate.assinar", corpo, *credencial.partes())) }
        }
        return null
    } catch (falha: FalhaDoNucleo) {
        controle.chamar("ponte.estado")
        return when (falha.codigo) {
            "passphrase.errada" -> t("A passphrase não confere. Nada foi assinado. Escreva igual ao que você anotou: maiúscula, acento e espaço contam.")
            "passphrase.espera" -> t("Muitas passphrases erradas. Tente de novo às %@.", Formato.relogio(Date(falha.dados.optDouble("ate", 0.0).toLong())))
            "envio.pedePassphrase" -> t("A folga da passphrase acabou. Toque de novo para enviar.")
            "envio.motor" -> falha.dados.optString("mensagem", "").ifEmpty { null } ?: t("O resgate não saiu. Nada foi enviado.")
            else -> Autorizacao.mensagemDeRecusa(falha) ?: t("O resgate não saiu. Nada foi enviado.")
        }
    } finally {
        passphrase?.bytes?.fill(0)
        if (passphrase != null) runCatching { app.escalibur.wallet.nucleo.Nucleo.chamar("passphrase.descartar", "{}") }
        controle.trabalhando = false
    }
}
