package app.escalibur.wallet.ui.ajustes

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInWindow
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.nucleo.Eventos
import app.escalibur.wallet.nucleo.FalhaDoNucleo
import app.escalibur.wallet.ui.Autorizacao
import app.escalibur.wallet.ui.Formato
import app.escalibur.wallet.ui.comp.BotaoPrimario
import app.escalibur.wallet.ui.comp.BotaoSecundario
import app.escalibur.wallet.ui.comp.BotaoTerciario
import app.escalibur.wallet.ui.comp.ContratoDePixels
import app.escalibur.wallet.ui.comp.DeslizeParaSeguir
import app.escalibur.wallet.ui.comp.Divisor
import app.escalibur.wallet.ui.comp.EnderecoEmBlocos
import app.escalibur.wallet.ui.comp.Faixa
import app.escalibur.wallet.ui.comp.Girando
import app.escalibur.wallet.ui.comp.Icone
import app.escalibur.wallet.ui.comp.Icones
import app.escalibur.wallet.ui.comp.LinhasDeRotuloEValor
import app.escalibur.wallet.ui.comp.ModoDoContrato
import app.escalibur.wallet.ui.comp.PlacaLaqueada
import app.escalibur.wallet.ui.comp.Ponto
import app.escalibur.wallet.ui.comp.SeloDaRede
import app.escalibur.wallet.ui.comp.TelaComBarra
import app.escalibur.wallet.ui.comp.TipoDeFaixa
import app.escalibur.wallet.ui.enviar.PedidoDePassphrase
import app.escalibur.wallet.ui.principal.Navegacao
import app.escalibur.wallet.ui.receber.opcional
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Altura
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import java.util.Date

/**
 * Ajustes > Seguranca > "Contratos instalados na carteira" (pedido do dono, 08/12/2026), como o `InstalledContractsView` do iOS:
 * so quando o dono toca em "Conferir", o nucleo pergunta a dois operadores de cada rede EVM ligada se a conta da carteira em
 * uso tem contrato instalado por delegacao (EIP-7702), tres redes por vez, e cada linha chega pelo evento "contratos".
 * Tocar no contrato abre a remocao (`FolhaDaRemocao`). Tudo o que importa e decidido no nucleo; aqui so a tela.
 *
 * Redesenhada a pedido do dono (10/12/2026), como no iOS: a cena em pixels no alto (`ContratoDePixels`), o titulo e o
 * andamento. As redes so aparecem depois de conferir: primeiro o que tem contrato, em destaque; as limpas numa linha so; as
 * que nao responderam com o "Tentar de novo" delas, sem segurar a tela.
 */
@Composable
fun TelaDeContratosInstalados() {
    val escopo = rememberCoroutineScope()
    var retrato by remember { mutableStateOf<JSONObject?>(null) }
    LaunchedEffect(Unit) {
        retrato = runCatching { Api.objeto("contratos.lista") }.getOrNull()
        Eventos.eventos.filter { it.nome == "contratos" }.collect { evento -> runCatching { retrato = JSONObject(evento.json) } }
    }
    val linhas = retrato?.optJSONArray("linhas")?.let { lista -> (0 until lista.length()).map { lista.getJSONObject(it) } } ?: emptyList()
    val conferindo = retrato?.optBoolean("conferindo") == true
    val parcial = retrato?.optBoolean("parcial") == true
    val carteira = retrato?.opcional("carteira")
    // `redes`: so estas (o "Tentar de novo" das que nao responderam); sem elas, todas.
    fun conferir(redes: List<String>? = null) {
        escopo.launch {
            val corpo = JSONObject().apply { redes?.let { put("redes", JSONArray(it)) } }
            runCatching { Api.objeto("contratos.conferir", corpo) }.getOrNull()?.let { retrato = it }
        }
    }
    fun estados(vararg quais: String) = linhas.filter { it.getString("estado") in quais }
    val instaladas = estados("contrato")
    val outroCodigo = estados("outroCodigo")
    val semResposta = estados("semResposta")
    // Na conferencia so das que nao responderam, estas estao sendo conferidas de novo (o resto da lista fica).
    val deNovo = if (parcial) estados("conferindo") else emptyList()
    val limpas = estados("limpa")
    val atencao = instaladas.size + outroCodigo.size
    val todasLimpas = atencao == 0 && semResposta.isEmpty() && deNovo.isEmpty() && limpas.isNotEmpty()
    val nenhumaRespondeu = atencao == 0 && limpas.isEmpty() && deNovo.isEmpty() && semResposta.isNotEmpty()
    // Antes de conferir, nenhuma rede listada; na conferencia de todas, so o andamento.
    val fase = when {
        conferindo && !parcial -> "conferindo"
        linhas.all { it.getString("estado") == "naoConferida" } -> "espera"
        else -> "resultado"
    }
    fun nomes(lista: List<JSONObject>) = lista.joinToString(", ") { it.getString("redeNome") }
    val rodape: (@Composable ColumnScope.() -> Unit)? = when {
        fase == "espera" -> ({ BotaoPrimario(t("Conferir"), ligado = linhas.isNotEmpty()) { conferir() } })
        fase == "resultado" && nenhumaRespondeu -> ({ BotaoPrimario(t("Tentar de novo")) { conferir() } })
        else -> null
    }
    TelaComBarra(aoVoltar = { Navegacao.fechar() }, rodape = rodape) { espaco ->
        // Antes de conferir e conferindo, a cena comeca na mesma altura da TELA (pedido do dono, 16/12/2026: "tem que subir o
        // conteudo dela um pouco", e o "conferindo" junto; o mesmo do iOS). Antes, os dois ficavam centrados no meio da tela
        // (14/12/2026): baixos demais, e cada um numa altura. Agora o que se ve da cena (sem o vao de cima, o caminho do bloco na
        // remocao) comeca a 33% da altura da tela: o bloco de antes de conferir sobe uns 40 pt ("era pra subir so um pouco";
        // a 28% tinha subido 84 e ficou alto demais), e passar de um ao outro nao faz a cena pular. O resultado, que e uma
        // lista, continua comecando no alto.
        val densidade = LocalDensity.current
        val alturaDaTela = LocalView.current.rootView.height.toFloat()
        var topoDaArea by remember { mutableFloatStateOf(0f) }
        val folgaDaCena = 156.dp - 6.dp * 17
        val topo = with(densidade) { (alturaDaTela * 0.33f - topoDaArea).toDp() } - espaco.calculateTopPadding() - folgaDaCena
        Column(
            Modifier.fillMaxSize()
                .onGloballyPositioned { topoDaArea = it.positionInWindow().y }
                .verticalScroll(rememberScrollState()).padding(espaco)
                .padding(top = if (fase == "resultado") Espaco.xs else maxOf(Espaco.xs, topo), bottom = if (fase == "resultado") Espaco.xl else Espaco.xs),
        ) {
            Column(Modifier.padding(horizontal = Espaco.margem)) {
                when (fase) {
                    "espera" -> CabecalhoDoContrato(
                        ModoDoContrato.espera, t("Contratos instalados na carteira"),
                        if (linhas.isEmpty()) t("Nenhuma rede compatível com Ethereum está ligada.")
                        else t("Um contrato instalado na conta (EIP-7702) pode mover o que entrar nela. Aqui o app pergunta a dois operadores de cada rede se a sua conta tem um."),
                    )
                    "conferindo" -> {
                        val feitas = linhas.count { it.getString("estado") !in setOf("conferindo", "naoConferida") }
                        CabecalhoDoContrato(ModoDoContrato.conferindo, t("Conferindo a conta"), t("%lld de %lld redes conferidas", feitas, linhas.size))
                    }
                    else -> when {
                        instaladas.isNotEmpty() -> CabecalhoDoContrato(
                            ModoDoContrato.instalado,
                            if (instaladas.size == 1) t("Contrato instalado em uma rede") else t("Contratos instalados em %lld redes", instaladas.size),
                            // Tocar para remover; na de observacao, so o que o contrato e.
                            if (instaladas.any { it.optBoolean("podeRemover") }) t("Um contrato instalado pode mover o que entrar na conta. Toque nele para conferir e remover.")
                            else t("Um contrato instalado pode mover o que entrar na conta."),
                        )
                        outroCodigo.isNotEmpty() -> CabecalhoDoContrato(ModoDoContrato.instalado, t("Código de contrato na conta"))
                        nenhumaRespondeu -> CabecalhoDoContrato(ModoDoContrato.espera, t("Não deu para conferir agora"),
                                                                t("Os operadores das redes não responderam. Confira a conexão e tente de novo."))
                        todasLimpas -> CabecalhoDoContrato(
                            ModoDoContrato.limpo, t("Nenhum contrato instalado"),
                            if (limpas.size == 1) t("A rede %@ não tem contrato instalado nesta conta.", limpas[0].getString("redeNome"))
                            else t("Nenhuma das %lld redes conferidas tem contrato instalado nesta conta.", limpas.size),
                        )
                        else -> CabecalhoDoContrato(ModoDoContrato.limpo, t("Nada instalado nas redes que responderam"))
                    }
                }
            }
            if (fase != "resultado") return@Column
            if (atencao > 0) {
                GrupoDeAjustes(Modifier.padding(top = Espaco.lg)) {
                    instaladas.forEachIndexed { indice, linha ->
                        if (indice > 0) Divisor()
                        LinhaDoContrato(linha, aoAbrir = if (carteira != null && linha.optBoolean("podeRemover")) ({
                            val rede = linha.getString("rede")
                            Navegacao.cobrir {
                                FolhaDaRemocao(carteira, rede) {
                                    escopo.launch { runCatching { Api.objeto("contratos.lista") }.getOrNull()?.let { retrato = it } }
                                }
                            }
                        }) else null)
                    }
                    outroCodigo.forEachIndexed { indice, linha ->
                        if (indice > 0 || instaladas.isNotEmpty()) Divisor()
                        LinhaDoContrato(linha, aoAbrir = null)
                    }
                }
            }
            Column(Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.lg), verticalArrangement = Arrangement.spacedBy(Espaco.md)) {
                if (limpas.isNotEmpty()) {
                    val titulo = when {
                        atencao == 0 -> t("Redes conferidas")
                        limpas.size == 1 -> t("Nada instalado na outra rede")
                        else -> t("Nada instalado nas outras %lld redes", limpas.size)
                    }
                    Ponto(Icones.visto, titulo, nomes(limpas))
                }
                if (deNovo.isNotEmpty()) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                        Girando(Paleta.tintaSuave, tamanho = 14.dp)
                        Text(t("Conferindo de novo: %@.", nomes(deNovo)), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                    }
                } else if (semResposta.isNotEmpty() && !nenhumaRespondeu) {
                    Column(verticalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                        Faixa(TipoDeFaixa.cautela, t("Não foi possível conferir: %@.", nomes(semResposta)))
                        BotaoSecundario(t("Tentar de novo")) { conferir(semResposta.map { it.getString("rede") }) }
                    }
                }
            }
            if (!nenhumaRespondeu && deNovo.isEmpty()) {
                BotaoTerciario(t("Conferir de novo"), Modifier.align(Alignment.CenterHorizontally).padding(top = Espaco.md)) { conferir() }
            }
        }
    }
}

/** O alto das telas de contrato instalado: a cena em pixels, o titulo e a linha de baixo, centrados, como "Remover carteira". */
@Composable
private fun CabecalhoDoContrato(modo: ModoDoContrato, titulo: String, subtitulo: String? = null) {
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
        ContratoDePixels(modo, Modifier.size(150.dp, 156.dp))
        Text(titulo, style = estilo(Tipo.titulo), color = Paleta.tinta, textAlign = TextAlign.Center, modifier = Modifier.padding(top = Espaco.xs))
        subtitulo?.let { Text(it, style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center) }
    }
}

/**
 * A rede com contrato: o logo, o nome e o contrato abreviado. `aoAbrir`: a remocao, no formato de aviso, com o endereco inteiro
 * e a taxa; nulo sem remocao aqui (rede sem tipo 4, observacao) ou com codigo que nao e delegacao, e a linha so mostra.
 */
@Composable
private fun LinhaDoContrato(linha: JSONObject, aoAbrir: (() -> Unit)?) {
    val contrato = linha.getString("estado") == "contrato"
    Column(
        Modifier.fillMaxWidth().heightIn(min = Altura.linha).then(if (aoAbrir != null) Modifier.clickable(onClick = aoAbrir) else Modifier)
            .padding(horizontal = Espaco.md, vertical = Espaco.sm),
        verticalArrangement = Arrangement.spacedBy(Espaco.xs),
    ) {
        Row(verticalAlignment = if (contrato) Alignment.CenterVertically else Alignment.Top, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
            SeloDaRede(linha.getString("rede"), linha.optString("coingecko"), 32.dp, Color.Transparent)
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(linha.getString("redeNome"), style = estilo(Tipo.linha), color = Paleta.tinta)
                if (contrato) {
                    linha.opcional("endereco")?.let { Text(t("Contrato %@", Formato.endereco(it)), style = estilo(Tipo.nota), color = Paleta.tintaSuave) }
                } else {
                    Text(t("Esta conta tem código de contrato nesta rede. Não é uma delegação, e o app não tem como remover."),
                         style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                }
            }
            if (aoAbrir != null) {
                Text(t("Remover"), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                Icone(Icones.avancar, Paleta.tintaApagada, tamanho = 13.dp)
            }
        }
        // Falta a moeda da rede para a taxa: dito ja na linha, alem da revisao.
        if (aoAbrir != null) linha.opcional("faltaTaxa")?.let {
            Text(it, style = estilo(Tipo.nota), color = Paleta.cautela, modifier = Modifier.padding(start = 32.dp + Espaco.sm))
        }
        // A rede em que o app nao monta a remocao.
        linha.opcional("nota")?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = Modifier.padding(start = 32.dp + Espaco.sm)) }
    }
}

/** O fechar da folha da remocao vai ao nucleo fora do escopo da tela, que morre quando ela sai. */
private val escopoDeFechar = CoroutineScope(SupervisorJob() + Dispatchers.Main)

/**
 * O botao "Remover contrato desta conta" dos avisos de delegacao (Receber, revisao da troca, da ponte e do envio), como o
 * `RemoveDelegationButton` do iOS. `alvo`: o que o nucleo mandou com o aviso (a carteira dona da marca e a rede em que ela foi
 * vista); sem ele, nada aparece (carteira de observacao, rede sem tipo 4, marca sem contrato).
 */
@Composable
fun BotaoDeRemoverContrato(alvo: JSONObject?, modifier: Modifier = Modifier) {
    val carteira = alvo?.opcional("carteira") ?: return
    val rede = alvo.opcional("rede") ?: return
    // O contrato visto numa rede em que o app nao monta a remocao (revisao final de 08/12/2026, como no iOS): sem botao, com
    // o porque e o que fazer.
    alvo.opcional("nota")?.let { nota ->
        Text(nota, style = estilo(Tipo.nota), color = Paleta.tintaSuave, modifier = modifier)
        return
    }
    BotaoSecundario(t("Remover contrato desta conta"), modifier.fillMaxWidth()) {
        Navegacao.cobrir { FolhaDaRemocao(carteira, rede) }
    }
}

/**
 * A remocao, no formato das telas de aviso que assinam e custam taxa (redesenhada a pedido do dono, 10/12/2026, como o
 * `RemoveDelegationSheet` do iOS): a cena do contrato se soltando no alto, o contrato e a conta inteiros na placa, o que
 * acontece ao remover, a taxa da rede e o deslizar de pixels no rodape; depois dele, a biometria ou o PIN de sempre. Por baixo,
 * o mesmo de antes: o plano (lido de novo em dois operadores e conferido byte a byte no nucleo), a credencial e, na carteira
 * com passphrase, a passphrase dos envios, a transmissao, o recibo e a releitura do codigo da conta.
 */
@Composable
fun FolhaDaRemocao(carteira: String, rede: String, aoSair: () -> Unit = {}) {
    val escopo = rememberCoroutineScope()
    var folha by remember { mutableStateOf<JSONObject?>(null) }
    var erro by remember { mutableStateOf<String?>(null) }
    var trabalhando by remember { mutableStateOf(false) }
    // O deslizar volta ao comeco quando a remocao nao sai desta tela (cancelou a biometria, erro antes de enviar).
    var tentativa by remember { mutableIntStateOf(0) }
    // O evento (ou a resposta) de uma folha mais velha, ou de um retrato mais velho da mesma folha, nao desenha por cima do
    // mais novo (revisao final de 08/12/2026): cada folha tem um numero, e cada retrato dela uma versao, os dois crescentes.
    fun aplicar(resposta: JSONObject?) {
        val nova = resposta?.optJSONObject("folha") ?: return
        val atual = folha
        if (atual != null) {
            val numero = nova.optInt("numero", 0)
            val deAgora = atual.optInt("numero", 0)
            if (numero < deAgora || (numero == deAgora && nova.optInt("versao", 0) < atual.optInt("versao", 0))) return
        }
        folha = nova
    }
    fun fechar() {
        if (folha?.optString("etapa") == "enviando") return
        // Fora do escopo da tela: o escopo dela morre ao sair, e a chamada nem sempre chegava ao nucleo (a folha ficava aberta
        // la). So a folha desta tela fecha: o numero vai junto.
        val numero = folha?.optInt("numero", 0) ?: 0
        escopoDeFechar.launch { runCatching { Api.objeto("contratos.fechar", JSONObject().apply { if (numero > 0) put("numero", numero) }) } }
        aoSair()
        Navegacao.fechar()
    }
    LaunchedEffect(Unit) {
        launch { Eventos.eventos.filter { it.nome == "contratos.folha" }.collect { evento -> runCatching { aplicar(JSONObject(evento.json)) } } }
        try {
            aplicar(Api.objeto("contratos.abrir", JSONObject().put("carteira", carteira).put("rede", rede)))
        } catch (falha: FalhaDoNucleo) {
            erro = t("Esta rede ainda não aceita a remoção pelo app. Remova pela carteira que instalou o contrato.")
        }
    }
    val etapa = folha?.optString("etapa") ?: "preparando"
    // Enviada: o recibo e, confirmada, o codigo da conta, a cada 4 s; o nucleo encerra em 4 minutos ("pendente").
    LaunchedEffect(etapa) {
        while (folha?.optString("etapa") == "esperando") {
            delay(4_000)
            runCatching { Api.objeto("contratos.acompanhar") }.getOrNull()?.let { aplicar(it) }
        }
    }
    BackHandler { fechar() }
    val f = folha
    val erroDaFolha = f?.opcional("erro")
    val linhas = f?.optJSONArray("linhas")?.let { lista -> (0 until lista.length()).map { lista.getJSONObject(it) } } ?: emptyList()
    val modo = when (etapa) {
        "revisao", "enviando", "esperando" -> ModoDoContrato.removendo
        "removido" -> ModoDoContrato.limpo
        "pendente" -> ModoDoContrato.conferindo
        else -> ModoDoContrato.instalado
    }
    val titulo = when (etapa) {
        "removido" -> t("Contrato removido")
        "continua" -> t("O contrato continua na conta")
        "pendente" -> t("Remoção enviada")
        else -> f?.optString("titulo")?.ifEmpty { null } ?: t("Remover contrato desta conta")
    }
    val subtitulo = when (etapa) {
        // B4: com o erro da preparacao, sem o "lendo" (a leitura acabou).
        "preparando" -> if (erroDaFolha == null && erro == null) t("Lendo a conta em dois operadores") else null
        "revisao" -> t("Antes de deslizar, confira o contrato e a taxa.")
        "enviando" -> t("Enviando")
        "esperando" -> f?.opcional("conferindo") ?: t("Enviada. Esperando a rede confirmar.")
        "removido" -> f?.let { t("Na rede %@.", it.getString("redeNome")) }
        // A rede ainda nao confirmou, ou confirmou e os operadores ainda mostram o contrato: o texto vem do nucleo.
        "pendente" -> f?.opcional("pendente") ?: t("A rede ainda não confirmou. Confira de novo em Contratos instalados na carteira daqui a pouco.")
        else -> null
    }
    val rodape: (@Composable ColumnScope.() -> Unit)? = when {
        etapa == "revisao" -> ({
            // O deslizar de pixels, como em todo passo que assina: um toque sem querer nao remove. Volta ao comeco com outro
            // plano ou quando a remocao nao sai desta tela.
            key(tentativa, f?.optString("plano")) {
                DeslizeParaSeguir(t("Deslize para remover"), ligado = linhas.isNotEmpty() && !trabalhando) {
                    val atual = f ?: return@DeslizeParaSeguir
                    escopo.launch {
                        erro = null
                        trabalhando = true
                        try { erro = assinarRemocao(atual) { aplicar(it) } } finally { trabalhando = false }
                        if (folha?.optString("etapa") == "revisao") tentativa++
                    }
                }
            }
        })
        etapa in setOf("removido", "continua", "pendente") -> ({ BotaoPrimario(t("Fechar")) { fechar() } })
        // B4 (caca de bugs de 09/12/2026, como no iOS): a preparacao falhou: o plano e refeito aqui, sem fechar e abrir.
        etapa == "preparando" && erroDaFolha != null && erro == null -> ({
            BotaoPrimario(t("Tentar de novo"), carregando = trabalhando) {
                if (trabalhando) return@BotaoPrimario
                escopo.launch {
                    trabalhando = true
                    try { runCatching { Api.objeto("contratos.preparar") }.getOrNull()?.let { aplicar(it) } } finally { trabalhando = false }
                }
            }
        })
        else -> null
    }
    // B7 (revisao final de 08/12/2026, como no iOS): durante "Enviando", nada fecha a tela.
    TelaComBarra(aoVoltar = if (etapa == "enviando") null else ({ fechar() }), iconeDoVoltar = Icones.fechar, rodape = rodape) { espaco ->
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(espaco).padding(horizontal = Espaco.margem)
                   .padding(top = Espaco.xs, bottom = Espaco.md)) {
            CabecalhoDoContrato(modo, titulo, subtitulo)
            Column(Modifier.padding(top = Espaco.lg), verticalArrangement = Arrangement.spacedBy(Espaco.md)) {
                when (etapa) {
                    "revisao" -> if (f != null && linhas.isNotEmpty()) RevisaoDaRemocao(f, linhas)
                    "removido" -> if (f != null) {
                        Faixa(TipoDeFaixa.cautela, f.getString("aviso"))
                        Ponto(Icones.disco, t("O que fica"), f.getString("gravado"))
                    }
                    "continua" -> if (f != null) Faixa(TipoDeFaixa.falha, f.getString("continua"))
                }
                // A rota publica na Ethereum e a falta da simulacao, depois do envio.
                if (etapa in setOf("esperando", "removido", "pendente")) {
                    f?.optJSONArray("notas")?.let { notas -> for (i in 0 until notas.length()) Text(notas.getString(i), style = estilo(Tipo.nota), color = Paleta.tintaSuave) }
                }
                (erro ?: erroDaFolha)?.let { Faixa(TipoDeFaixa.falha, it) }
            }
        }
    }
}

/**
 * O contrato e a conta inteiros na placa clara (conferiveis caractere por caractere), o que a remocao e, faz e deixa, as demais
 * linhas do plano (a carteira e a taxa da rede antes de assinar) e o aviso fixo. A placa no desenho da `PlanVerbatimPlate` do iOS.
 */
@Composable
private fun ColumnScope.RevisaoDaRemocao(f: JSONObject, linhas: List<JSONObject>) {
    val placa = linhas.filter { it.optBoolean("verbatim") }
    if (placa.isNotEmpty()) {
        Column(Modifier.fillMaxWidth().background(Paleta.viva, PlacaLaqueada(20.dp)).padding(Espaco.base),
               verticalArrangement = Arrangement.spacedBy(Espaco.sm)) {
            placa.forEachIndexed { indice, linha ->
                Column(Modifier.padding(top = if (indice == 0) 0.dp else Espaco.xs), verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                    Text(linha.getString("rotulo"), style = estilo(Tipo.nota), color = Paleta.placaApagada)
                    val valor = linha.getString("valor")
                    if (valor.length >= 26 && !valor.contains(" ")) EnderecoEmBlocos(valor, naPlaca = true)
                    else Text(valor, style = estilo(Tipo.mono), fontWeight = FontWeight.Bold, color = Paleta.placaTinta)
                }
            }
        }
    }
    Column(Modifier.padding(vertical = Espaco.xs), verticalArrangement = Arrangement.spacedBy(Espaco.md)) {
        Ponto(Icones.documento, t("O que é"), t("Um contrato instalado pela EIP-7702. Enquanto estiver na conta, ele pode mover o que entrar nela."))
        f.opcional("faz")?.let { Ponto(Icones.menosCirculoCheio, t("O que a remoção faz"), it) }
        Ponto(Icones.disco, t("O que fica"), f.getString("gravado"))
    }
    LinhasDeRotuloEValor(linhas.filter { !it.optBoolean("verbatim") }.map { it.getString("rotulo") to it.getString("valor") })
    Faixa(TipoDeFaixa.risco, f.getString("aviso"))
}

/**
 * Assina e transmite pelo nucleo. A carteira com passphrase pede ela antes da biometria ou do PIN, como nos envios; o nucleo
 * confere dentro do assinador. Devolve o texto do erro, ou nil.
 */
private suspend fun assinarRemocao(folha: JSONObject, aplicar: (JSONObject) -> Unit): String? {
    if (folha.optBoolean("semConferencia")) return t("Esta versão do app não consegue conferir a passphrase desta carteira, e ela não assina aqui. As palavras com a passphrase continuam abrindo a carteira em qualquer carteira BIP-39.")
    var passphrase: PedidoDePassphrase.Resposta? = null
    if (folha.optBoolean("pedePassphrase")) {
        passphrase = PedidoDePassphrase.pedir(folha.optString("nomeDaCarteira"), null, ofereceFolga = true) ?: return null
    }
    val naoSaiu = t("A remoção não saiu. Nada foi enviado.")
    try {
        // A passphrase vai para o nucleo antes do PIN, num buffer seguro dele, e a daqui sai zerada ja, como na troca.
        passphrase?.let { Api.comSegredo("passphrase.entregar", JSONObject(), it.bytes) }
        if (passphrase != null && !app.escalibur.wallet.ui.Ciclo.primeiroPlano) return null
        Autorizacao.tentando(folha.optString("titulo")) { credencial ->
            // O numero da folha e o plano que o dono viu: o nucleo recusa se a revisao de la ja for outra.
            val corpo = JSONObject().put("credencial", credencial.json()).put("numero", folha.optInt("numero", 0)).put("plano", folha.optString("plano"))
            passphrase?.folga?.let { corpo.put("folga", it) }
            aplicar(Api.comSegredo("contratos.assinar", corpo, *credencial.partes()))
        }
        return null
    } catch (falha: FalhaDoNucleo) {
        runCatching { Api.objeto("contratos.folha") }.getOrNull()?.let(aplicar)
        return when (falha.codigo) {
            "passphrase.errada" -> t("A passphrase não confere. Nada foi assinado. Escreva igual ao que você anotou: maiúscula, acento e espaço contam.")
            "passphrase.espera" -> t("Muitas passphrases erradas. Tente de novo às %@.", Formato.relogio(Date(falha.dados.optDouble("ate", 0.0).toLong())))
            "envio.pedePassphrase" -> t("A folga da passphrase acabou. Toque de novo para enviar.")
            "envio.motor", "autoteste.assinatura" -> falha.dados.optString("mensagem", "").ifEmpty { null } ?: naoSaiu
            else -> Autorizacao.mensagemDeRecusa(falha) ?: naoSaiu
        }
    } finally {
        passphrase?.bytes?.fill(0)
        if (passphrase != null) runCatching { app.escalibur.wallet.nucleo.Nucleo.chamar("passphrase.descartar", "{}") }
    }
}
