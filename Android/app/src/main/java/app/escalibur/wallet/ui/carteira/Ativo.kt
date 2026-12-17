package app.escalibur.wallet.ui.carteira

import app.escalibur.wallet.ui.textos
import androidx.compose.runtime.mutableIntStateOf
import org.json.JSONObject
import app.escalibur.wallet.ui.comp.TipoDeFaixa
import app.escalibur.wallet.ui.comp.Faixa
import app.escalibur.wallet.ui.comp.Confirmacao
import android.net.Uri
import android.content.Intent
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.style.TextOverflow
import app.escalibur.wallet.ui.comp.BotaoTerciario
import app.escalibur.wallet.ui.comp.Esqueleto
import app.escalibur.wallet.ui.comp.TelaComBarra
import app.escalibur.wallet.ui.comp.TextoNumerico
import app.escalibur.wallet.ui.mercado.BotaoFavorito
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.ui.App
import app.escalibur.wallet.ui.Carteira
import app.escalibur.wallet.ui.Formato
import app.escalibur.wallet.ui.atividade.DetalheDaAtividade
import app.escalibur.wallet.ui.atividade.LinhaDaAtividade
import app.escalibur.wallet.ui.atividade.Movimento
import app.escalibur.wallet.ui.comp.Avisos
import app.escalibur.wallet.ui.comp.BotaoPrimario
import app.escalibur.wallet.ui.comp.BotaoSecundario
import app.escalibur.wallet.ui.comp.CabecalhoDaFolha
import app.escalibur.wallet.ui.comp.CabecalhoDeFolha
import app.escalibur.wallet.ui.comp.Icone
import app.escalibur.wallet.ui.comp.Icones
import app.escalibur.wallet.ui.comp.LogoDaMoeda
import app.escalibur.wallet.ui.comp.SecaoDoGrafico
import app.escalibur.wallet.ui.comp.SeloDaRede
import app.escalibur.wallet.ui.comp.Transferencia
import app.escalibur.wallet.ui.enviar.FluxoDeEnviar
import app.escalibur.wallet.ui.objetos
import app.escalibur.wallet.ui.principal.Navegacao
import kotlinx.coroutines.launch
import app.escalibur.wallet.ui.trocar.ControleDaTroca
import app.escalibur.wallet.ui.principal.Aba
import androidx.compose.runtime.rememberCoroutineScope
import app.escalibur.wallet.ui.receber.FluxoDeReceber
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Altura
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo

/** O "Gravar agora": a copia que faltou, pelas palavras ou so pela passphrase. */
@Composable
fun CopiaAgora(carteira: Carteira) = FluxoDeRevelar(carteira, copia = true) { Navegacao.fechar() }

/** Um ativo da carteira, numa rolagem so: a posicao e o numero grande; o preco, com o grafico, vem logo abaixo. */
@Composable
fun DetalheDoAtivo(id: String) {
    val contexto = LocalContext.current
    val escopo = rememberCoroutineScope()
    val retrato = Saldos.retrato
    val linha = retrato.todasAsLinhas.firstOrNull { it.id == id }
    val oculto = App.ocultarSaldos
    val moeda = App.estado.moeda
    var historico by remember { mutableStateOf<List<Movimento>?>(null) }
    // Sem nenhuma rede do ativo respondendo, o aviso com o tentar de novo; com todas sem historico nesta versao, o porque. Antes,
    // os dois viravam "Nenhum movimento", o que enganava.
    var falhou by remember(id) { mutableStateOf(false) }
    var semHistorico by remember(id) { mutableStateOf<String?>(null) }
    var tentativa by remember(id) { mutableIntStateOf(0) }
    LaunchedEffect(id, tentativa) {
        historico = null
        falhou = false
        semHistorico = null
        val ids = linha?.posicoes?.map { it.ativo }.orEmpty()
        val redes = linha?.posicoes?.map { it.rede }?.toSet().orEmpty()
        val nomes = linha?.posicoes?.map { it.redeNome }?.toSet().orEmpty()
        val lido = runCatching {
            val guardado = Api.objeto("atividade.mostrar")
            if (guardado.optBoolean("lidaUmaVez") && tentativa == 0) guardado
            else Api.objeto("atividade.atualizar", JSONObject().put("forcar", tentativa > 0))
        }.getOrNull()
        if (lido == null) {
            falhou = true
            historico = emptyList()
            return@LaunchedEffect
        }
        val itens = lido.optJSONArray("itens").objetos().map(::Movimento)
            .filter { m -> linha != null && (m.coingecko == linha.coingecko && linha.coingecko != null || ids.any { it.startsWith(m.rede) && m.simbolo == linha.simbolo }) }
        if (itens.isEmpty() && redes.isNotEmpty()) {
            val sem = lido.optJSONArray("semHistorico").objetos().filter { it.optString("rede") in redes }
            val falhas = lido.optJSONArray("falhas").textos().toSet()
            when {
                sem.size == redes.size -> semHistorico = t(
                    "O histórico de %@ não aparece aqui: nenhum serviço gratuito publica o histórico dessas redes sem cadastro. O saldo aparece na Carteira, e o histórico completo, no explorador da rede.",
                    juntar(sem.map { it.optString("nome") }),
                )
                nomes.all { it in falhas } -> falhou = true
            }
        }
        historico = itens
    }
    if (linha == null) {
        TelaComBarra(aoVoltar = { Navegacao.fechar() }) {}
        return
    }
    val observacao = App.estado.carteira?.observacao == true
    var podeTrocar by remember(id) { mutableStateOf(false) }
    // As redes que podem trocar, posicao por posicao (o `tradable` do iOS): a pergunta "De qual rede trocar?" so lista essas.
    var trocaveis by remember(id) { mutableStateOf(setOf<String>()) }
    LaunchedEffect(id) {
        podeTrocar = ControleDaTroca.permite(linha.posicoes.map { it.ativo })
        trocaveis = linha.posicoes.map { it.ativo }.filter { ControleDaTroca.permite(listOf(it)) }.toSet()
    }
    val ativo = linha.posicoes.firstOrNull()?.ativo
    // A moeda em mais de uma rede: a pergunta "de qual rede?" antes de enviar, trocar ou receber. Antes os tres iam sempre
    // para a primeira rede da linha (pedido do dono, 07/12/2026, como no iOS).
    // Sem as posicoes nao lidas agora: o ultimo saldo conhecido so aparece (pentest de 15/12/2026, D12).
    val comSaldo = linha.posicoes.filter { p -> !p.naoLida && p.quantidade.any { it != '0' } }
    val deReceber = linha.receber.ifEmpty { linha.posicoes }
    fun perguntar(titulo: String, redes: List<Posicao>, acao: (String) -> Unit) = Navegacao.folha(media = true) {
        EscolhaDaRede(titulo, redes, linha.simbolo, oculto) { escolhido ->
            Navegacao.fechar()
            acao(escolhido)
        }
    }
    fun trocar(deQual: String) {
        escopo.launch {
            if (!ControleDaTroca.preparar(deQual, vende = true)) return@launch
            Navegacao.fecharTudo()
            Navegacao.aba = Aba.trocar
        }
    }
    TelaComBarra(
        aoVoltar = { Navegacao.fechar() },
        centro = {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                LogoDaMoeda(linha.logo, linha.simbolo, 20.dp, naoConferido = !linha.conferido && !linha.reconhecido, logoConfirmada = linha.reconhecido)
                Text(linha.nome, style = estilo(Tipo.acao), color = Paleta.tinta, maxLines = 1, overflow = TextOverflow.Ellipsis)
                if (linha.custom) SeloDeToken(TipoDeSelo.custom)
                if (linha.imita) SeloDeToken(TipoDeSelo.suspeito)
            }
        },
        acoes = if (linha.coingecko != null) ({ BotaoFavorito(linha.coingecko) }) else null,
        rodape = if (observacao) null else ({
            Row(horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                BotaoSecundario(t("Enviar"), Modifier.weight(1f), altura = Altura.primaria) {
                    if (comSaldo.size > 1) perguntar(t("De qual rede enviar?"), comSaldo) { Navegacao.cobrir { FluxoDeEnviar(it) } }
                    else Navegacao.cobrir { FluxoDeEnviar(comSaldo.firstOrNull()?.ativo ?: ativo) }
                }
                BotaoSecundario(t("Receber"), Modifier.weight(1f), altura = Altura.primaria) {
                    if (deReceber.size > 1) perguntar(t("Em qual rede receber?"), deReceber) { Navegacao.folha { FluxoDeReceber(it) } }
                    else Navegacao.folha { FluxoDeReceber(deReceber.firstOrNull()?.ativo ?: ativo) }
                }
                if (podeTrocar && ativo != null) {
                    BotaoPrimario(t("Trocar"), Modifier.weight(1f)) {
                        val paraTrocar = comSaldo.filter { it.ativo in trocaveis }
                        if (paraTrocar.size > 1) perguntar(t("De qual rede trocar?"), paraTrocar) { trocar(it) }
                        else trocar(paraTrocar.firstOrNull()?.ativo ?: ativo)
                    }
                }
            }
        }),
    ) { espaco ->
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(espaco).padding(top = Espaco.sm, bottom = Espaco.xl)) {
            // A posicao: o valor vem da carteira de agora, para a cotacao que chega depois aparecer aqui tambem.
            Column(Modifier.padding(horizontal = Espaco.margem), verticalArrangement = Arrangement.spacedBy(Espaco.xxs)) {
                Text(t("Sua posição"), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                val valor = linha.valor
                if (!oculto && valor == null && Saldos.esperandoPreco(linha)) {
                    Esqueleto(150.dp, 26.dp, Modifier.padding(vertical = 4.dp))
                } else {
                    val estimativa = linha.foraDoTotal && !oculto && valor != null
                    TextoNumerico(if (oculto) "R$ ••••••" else valor?.let { (if (estimativa) "≈ " else "") + Formato.valor(it, moeda) } ?: t("sem preço"),
                                  estilo(Tipo.numero), if (estimativa) Paleta.tintaSuave else Paleta.tinta, valor = valor)
                }
                Text(if (oculto) "••••" else Formato.cripto(linha.total, linha.casas, linha.simbolo, Formato.EstiloCripto.cheio), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                // Token que chegou sozinho: o preco vem de uma fonte so e o valor nao entra no total (C1).
                if (linha.foraDoTotal && valor != null) {
                    Text(t("Estimativa de uma fonte só, fora do saldo total."), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                }
            }
            val primeira = linha.posicoes.firstOrNull()
            when {
                linha.custom && primeira != null -> {
                    // Moeda custom: o dono conferiu e adicionou o contrato; o grafico vem dele (CoinGecko ou, sem listagem, a pool de DEX).
                    Box(Modifier.padding(top = Espaco.lg)) {
                        SecaoDoGrafico(null, linha.preco, linha.variacao24h, moeda, precoGrande = false, contrato = primeira.ativo)
                    }
                    DetalhesDaCustom(linha, primeira, moeda, Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.lg))
                }
                linha.reconhecido -> {
                    // Reconhecida pelo CoinGecko: o grafico de la, o aviso de que nao e da lista conferida e o contrato inteiro de cada rede.
                    linha.grafico?.let { id ->
                        Box(Modifier.padding(top = Espaco.lg)) {
                            SecaoDoGrafico(id, linha.preco, linha.variacao24h, moeda, precoGrande = false)
                        }
                    }
                    Column(Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.lg), verticalArrangement = Arrangement.spacedBy(Espaco.md)) {
                        Faixa(TipoDeFaixa.neutra, t("Listada no CoinGecko, não conferida pela Escalibur"),
                              mensagem = t("O nome, o símbolo e a logo vêm do CoinGecko, que lista este contrato. A troca fica só para as moedas da lista conferida. Ao enviar, confira o contrato inteiro."))
                        // Primeiro o contrato, depois o que ele faz, colados (como no iOS).
                        for (posicao in linha.posicoes) {
                            Column(verticalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                                PainelDoAtivo(posicao.ativo)
                                LeituraDoContrato(posicao.ativo)
                            }
                        }
                    }
                }
                else -> {
                    // Da lista: o grafico pelo id, com a pool de DEX do contrato de reserva. Sem id, pelo contrato, so se ele ja tem
                    // preco (token suspeito nunca tem preco, entao nunca ganha grafico).
                    val pelaPool = linha.posicoes.firstOrNull { it.contrato != null && !it.contrato.contains(":") }?.ativo
                    val peloContrato = if (linha.coingecko == null && linha.preco != null) primeira?.ativo else null
                    if (linha.coingecko != null || peloContrato != null) {
                        Box(Modifier.padding(top = Espaco.lg)) {
                            SecaoDoGrafico(linha.coingecko, linha.preco, linha.variacao24h, moeda, estavel = linha.estavel, precoGrande = false,
                                           contrato = peloContrato, reserva = if (linha.coingecko != null) pelaPool else null)
                        }
                    }
                    peloContrato?.let { AvisoDoContrato(it, Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.lg)) }
                    if (linha.posicoes.size > 1) PorRede(linha, oculto, Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.xl))
                    primeira?.let { LinhaDoContrato(it, Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.lg)) }
                    // A leitura do contrato que a linha acima mostra (o da primeira rede).
                    primeira?.let { LeituraDoContrato(it.ativo, Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.sm)) }
                }
            }
            AtividadeDoAtivo(historico, linha.simbolo, oculto, falhou, semHistorico, Modifier.padding(top = Espaco.xl)) { tentativa++ }
        }
    }
}

/** A secao "Atividade" da pagina do ativo: as ultimas oito, e o caminho para a lista inteira na aba Atividade. */
@Composable
private fun AtividadeDoAtivo(
    historico: List<Movimento>?, simbolo: String, oculto: Boolean, falhou: Boolean, semHistorico: String?, modifier: Modifier = Modifier,
    aoTentarDeNovo: () -> Unit,
) {
    val lendoTexto = t("Lendo o histórico")
    Column(modifier) {
        Text(t("Atividade"), style = estilo(Tipo.cabecalho), color = Paleta.tinta, modifier = Modifier.padding(horizontal = Espaco.margem).padding(bottom = Espaco.xs))
        // Lendo: tres linhas que pulsam, da altura e do desenho da linha lida (logo de 40, titulo, subtitulo, valor), e as linhas
        // chegam num esmaecer; antes o lugar ficava escuro e o conteudo pulava (pedido do dono, 17/12/2026, como no iOS).
        androidx.compose.animation.Crossfade(historico == null, animationSpec = androidx.compose.animation.core.tween(220), label = "atividade") { lendo ->
        Column {
        when {
            lendo || historico == null -> Column(Modifier.semantics(mergeDescendants = true) { contentDescription = lendoTexto }) {
                repeat(3) {
                    Row(Modifier.fillMaxWidth().heightIn(min = Altura.linha).padding(horizontal = Espaco.margem), verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                        Esqueleto(40.dp, 40.dp)
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(8.dp)) { Esqueleto(120.dp, 14.dp); Esqueleto(80.dp, 11.dp) }
                        Esqueleto(72.dp, 14.dp)
                    }
                }
            }
            historico.isEmpty() && semHistorico != null -> Text(semHistorico, style = estilo(Tipo.nota), color = Paleta.tintaSuave,
                                                                modifier = Modifier.padding(horizontal = Espaco.margem))
            historico.isEmpty() && falhou -> Faixa(TipoDeFaixa.neutra, t("Não foi possível ler os movimentos agora."), Modifier.padding(horizontal = Espaco.margem),
                                                   tituloDaAcao = t("Tentar de novo"), acao = aoTentarDeNovo)
            historico.isEmpty() -> Text(t("Nenhum movimento de %@ ainda. Envios, recebimentos e trocas aparecem aqui.", simbolo), style = estilo(Tipo.nota),
                                        color = Paleta.tintaSuave, modifier = Modifier.padding(horizontal = Espaco.margem))
            else -> {
                for (m in historico.take(8)) LinhaDaAtividade(m, oculto) { Navegacao.abrir { DetalheDaAtividade(m) } }
                if (historico.size > 8) {
                    BotaoTerciario(t("Ver tudo na Atividade"), Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.xs)) {
                        Navegacao.fecharTudo()
                        Navegacao.aba = Aba.atividade
                    }
                }
            }
        }
        }
        }
    }
}

@Composable
private fun PorRede(linha: Linha, oculto: Boolean, modifier: Modifier = Modifier) {
    Column(modifier, verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
        Text(t("Por rede"), style = estilo(Tipo.cabecalho), color = Paleta.tinta)
        for (posicao in linha.posicoes) {
            val rede = Redes.rede(posicao.rede)
            // Nao lida agora: apagada (pentest de 15/12/2026, D12).
            Row(Modifier.fillMaxWidth().height(36.dp).alpha(if (posicao.naoLida) 0.45f else 1f), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                SeloDaRede(posicao.rede, rede?.coingecko ?: posicao.rede, 20.dp, Paleta.vazio)
                Text(posicao.redeNome, style = estilo(Tipo.corpo), color = Paleta.tinta, modifier = Modifier.weight(1f))
                Text(if (oculto) "•••" else Formato.cripto(posicao.quantidade, posicao.casas, linha.simbolo, Formato.EstiloCripto.cheio),
                     style = estilo(Tipo.nota), color = Paleta.tintaSuave)
            }
            // Pentest de 15/12/2026, L1: sem leitura de verdade ha mais de 6 horas, fora do total, com a hora (como no iOS).
            posicao.naoLidaDesde?.let { desde ->
                val quando = java.text.DateFormat.getDateTimeInstance(java.text.DateFormat.MEDIUM, java.text.DateFormat.SHORT, Formato.locale).format(desde)
                Text(t("Não lido desde %@. Fora do saldo total até a próxima leitura.", quando), style = estilo(Tipo.nota), color = Paleta.tintaApagada)
            }
        }
    }
}

/** O contrato de um token da lista, curto, com copiar e ver no explorador. */
@Composable
private fun LinhaDoContrato(posicao: Posicao, modifier: Modifier = Modifier) {
    val contexto = LocalContext.current
    val contrato = posicao.contrato ?: return
    if (contrato.contains(":")) return
    val detalhe = detalheDoToken(posicao.ativo)
    Row(modifier, verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(if (posicao.rede == "xrpl") t("Contrato no %@", posicao.redeNome) else t("Contrato na %@", posicao.redeNome), style = estilo(Tipo.nota), color = Paleta.tintaApagada)
            Text(Formato.endereco(contrato), style = estilo(Tipo.monoPequeno), color = Paleta.tintaSuave)
        }
        Box(Modifier.size(Altura.toque).clickable {
            Transferencia.copiar(contexto, contrato)
            Avisos.mostrar(t("Contrato copiado."))
        }, contentAlignment = Alignment.Center) { Icone(Icones.copiar, Paleta.tintaSuave, tamanho = 15.dp, descricao = t("Copiar contrato")) }
        detalhe?.optJSONObject("token")?.optString("explorador")?.takeIf { it.startsWith("https://") }?.let { url ->
            val nome = detalhe.optJSONObject("token")?.optString("exploradorNome").orEmpty()
            Box(Modifier.size(Altura.toque).clickable {
                runCatching { contexto.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
            }, contentAlignment = Alignment.Center) { Icone(Icones.setaDiagonal, Paleta.tintaSuave, tamanho = 15.dp, descricao = t("Ver no %@", nome)) }
        }
    }
}

/** O que o nucleo sabe do contrato deste ativo ("tokens.detalhe"), lido uma vez por tela. */
@Composable
private fun detalheDoToken(ativo: String): JSONObject? {
    var detalhe by remember(ativo) { mutableStateOf<JSONObject?>(null) }
    LaunchedEffect(ativo) { detalhe = runCatching { Api.objeto("tokens.detalhe", JSONObject().put("id", ativo)) }.getOrNull() }
    return detalhe
}

/** O contrato inteiro de uma rede do ativo, no painel com copiar e explorador. */
@Composable
private fun PainelDoAtivo(ativo: String) {
    detalheDoToken(ativo)?.optJSONObject("token")?.let { PainelDoContrato(it) }
}

/** Moeda custom: preco so por contrato, o aviso recolhido, o contrato inteiro, o envio indisponivel e remover. */
@Composable
private fun DetalhesDaCustom(linha: Linha, posicao: Posicao, moeda: String, modifier: Modifier = Modifier) {
    val escopo = rememberCoroutineScope()
    val token = detalheDoToken(posicao.ativo)?.optJSONObject("token")
    var removendo by remember { mutableStateOf(false) }
    Column(modifier, verticalArrangement = Arrangement.spacedBy(Espaco.md)) {
        Text(linha.preco?.let { t("Preço por contrato: %@ cada.", Formato.preco(it, moeda)) } ?: t("Sem preço confiável por contrato. Fica fora do saldo total."),
             style = estilo(Tipo.nota), color = Paleta.tintaSuave)
        // Recolhido numa linha; o porque abre num toque, como no iOS.
        CautelaQueAbre(t("Moeda custom, não verificada"), qualquerUmCriaToken)
        // O aviso de quando ela foi adicionada, que nao some depois de salva (C3).
        if (linha.imita) Faixa(TipoDeFaixa.cautela, t("Suspeito"), mensagem = t("O nome ou o símbolo imita o de uma moeda conhecida, com outro contrato."))
        Column(verticalArrangement = Arrangement.spacedBy(Espaco.sm)) {
            token?.let { PainelDoContrato(it) }
            LeituraDoContrato(posicao.ativo)
        }
        token?.optString("envioIndisponivel")?.takeIf { it.isNotEmpty() && it != "null" }?.let {
            Faixa(TipoDeFaixa.neutra, t("Envio indisponível nesta rede"), mensagem = it)
        }
        BotaoTerciario(t("Remover moeda custom")) { removendo = true }
    }
    if (removendo) {
        Confirmacao(
            t("Remover %@?", linha.simbolo), t("A moeda some da Carteira, de Receber e de Enviar. O saldo continua na rede, e você pode adicionar de novo."),
            t("Remover"),
            aoConfirmar = {
                removendo = false
                escopo.launch {
                    runCatching { for (p in linha.posicoes) Api.objeto("tokens.remover", JSONObject().put("id", p.ativo)) }
                    Navegacao.fechar()
                }
            },
            aoCancelar = { removendo = false },
        )
    }
}

/** "Stellar", "Stellar e Dogecoin", "Stellar, Dogecoin e Sui": a lista com o "e" do idioma. */
private fun juntar(itens: List<String>): String = when (itens.size) {
    0 -> ""
    1 -> itens[0]
    else -> t("%@ e %@", itens.dropLast(1).joinToString(", "), itens.last())
}

/**
 * "De qual rede?": a moeda que a carteira tem em mais de uma rede, antes de enviar, trocar ou receber. Uma linha por rede, com a
 * logo da rede, o nome e o que ha disponivel nela (nada, no Receber, onde nao ha saldo). O mesmo desenho do `NetworkChoiceSheet`
 * do iOS.
 */
@Composable
private fun EscolhaDaRede(titulo: String, redes: List<Posicao>, simbolo: String, oculto: Boolean, aoEscolher: (String) -> Unit) {
    Column(Modifier.fillMaxWidth().background(Paleta.vazio).navigationBarsPadding()) {
        CabecalhoDaFolha(titulo, { Navegacao.fechar() })
        Column(Modifier.verticalScroll(rememberScrollState()).padding(vertical = Espaco.xs)) {
            for (posicao in redes) {
                Row(
                    Modifier.fillMaxWidth().clickable { aoEscolher(posicao.ativo) }.heightIn(min = Altura.linha).padding(horizontal = Espaco.margem),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
                ) {
                    SeloDaRede(posicao.rede, Redes.rede(posicao.rede)?.coingecko ?: "", 40.dp, anel = Paleta.vazio)
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(posicao.redeNome, style = estilo(Tipo.linha), color = Paleta.tinta, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        if (posicao.quantidade.any { it != '0' }) {
                            Text(if (oculto) "••••" else Formato.cripto(posicao.disponivel, posicao.casas, simbolo), style = estilo(Tipo.nota),
                                 color = Paleta.tintaSuave, maxLines = 1)
                        }
                    }
                    Icone(Icones.avancar, Paleta.tintaApagada, tamanho = 14.dp)
                }
            }
        }
    }
}
