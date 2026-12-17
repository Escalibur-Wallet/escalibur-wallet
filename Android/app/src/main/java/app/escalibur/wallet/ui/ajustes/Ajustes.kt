package app.escalibur.wallet.ui.ajustes

import app.escalibur.wallet.ui.comp.LocalEspacoDaBarra
import app.escalibur.wallet.ui.Ciclo
import app.escalibur.wallet.ui.avisos.TelaDoRecebimento
import app.escalibur.wallet.ui.avisos.TelaDosAlertas
import app.escalibur.wallet.ui.avisos.resumoDoRecebimento
import app.escalibur.wallet.ui.avisos.resumoDosAlertas
import app.escalibur.wallet.ui.envelope.FluxoDeAbrirEnvelope
import app.escalibur.wallet.ui.envelope.FluxoDeLacrar
import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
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
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.semantics.semantics
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.size
import app.escalibur.wallet.BuildConfig
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.ui.App
import app.escalibur.wallet.ui.Carteira
import app.escalibur.wallet.ui.Formato
import app.escalibur.wallet.ui.carteira.AdicionarCarteira
import app.escalibur.wallet.ui.carteira.CopiaAgora
import app.escalibur.wallet.ui.carteira.FluxoDeRevelar
import app.escalibur.wallet.ui.carteira.GlifoDaCarteira
import app.escalibur.wallet.ui.carteira.rememberOrdemDasCarteiras
import app.escalibur.wallet.ui.carteira.arrastavel
import androidx.compose.ui.zIndex
import app.escalibur.wallet.ui.carteira.Redes
import app.escalibur.wallet.ui.comp.Avisos
import app.escalibur.wallet.ui.comp.BotaoDestrutivo
import app.escalibur.wallet.ui.comp.BotaoSecundario
import app.escalibur.wallet.ui.comp.Confirmacao
import app.escalibur.wallet.ui.comp.Icone
import app.escalibur.wallet.ui.comp.Icones
import app.escalibur.wallet.ui.comp.SeloDaRede
import app.escalibur.wallet.ui.comp.TituloDeAba
import app.escalibur.wallet.ui.comp.Transferencia
import app.escalibur.wallet.ui.legal.DocumentoLegal
import app.escalibur.wallet.ui.legal.FolhaLegal
import app.escalibur.wallet.ui.principal.Navegacao
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Altura
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import kotlinx.coroutines.launch
import org.json.JSONObject
import app.escalibur.wallet.ui.carteira.RemocaoDeCarteira
import app.escalibur.wallet.ui.carteira.TelaDeRemover
import app.escalibur.wallet.ui.carteira.LinhaQueApaga
import java.util.Date

/** S1: Ajustes. */
@Composable
fun TelaDeAjustes() {
    val estado = App.estado
    var alertas by remember { mutableStateOf<String?>(null) }
    var recebimento by remember { mutableStateOf<String?>(null) }
    // Ao voltar de uma subtela: o resumo de agora.
    LaunchedEffect(Navegacao.pilha.size, Navegacao.sobre.size, Ciclo.vinda) {
        alertas = resumoDosAlertas()
        recebimento = resumoDoRecebimento()
    }
    Column(Modifier.fillMaxSize().background(Paleta.vazio).statusBarsPadding().verticalScroll(rememberScrollState()).padding(bottom = Espaco.xl + LocalEspacoDaBarra.current)) {
        TituloDeAba(t("Ajustes"))
        GrupoDeAjustes(Modifier.padding(top = Espaco.lg)) {
            LinhaDeAjuste(Icones.carteiraContorno, t("Carteiras"), "${estado.carteiras.size}") { Navegacao.abrir { TelaDeCarteiras() } }
            LinhaDeAjuste(Icones.cadeado, t("Segurança")) { Navegacao.abrir { TelaDeSeguranca() } }
            LinhaDeAjuste(Icones.livro, t("Endereços salvos"), estado.contatos.takeIf { it > 0 }?.toString()) { Navegacao.abrir { TelaDeContatos() } }
            LinhaDeAjuste(Icones.envelopeAberto, t("Abrir um envelope")) { Navegacao.cobrir { FluxoDeAbrirEnvelope() } }
        }
        SecaoDeAjustes(t("Preferências")) {
            val ligadas = (Redes.todas.size - estado.redesDesligadas.size).coerceAtLeast(0)
            LinhaDeAjuste(Icones.rede, t("Redes"), t("%lld ligadas", ligadas)) { Navegacao.abrir { TelaDeRedes() } }
            LinhaDeAjuste(Icones.sino, t("Alertas de preço"), alertas) { Navegacao.abrir { TelaDosAlertas() } }
            LinhaDeAjuste(Icones.receberCirculo, t("Aviso de recebimento"), recebimento) { Navegacao.abrir { TelaDoRecebimento() } }
        }
        SecaoDeAjustes(t("Sobre")) {
            LinhaDeAjuste(Icones.pergunta, t("Suporte")) { Navegacao.abrir { TelaDeSuporte() } }
            LinhaDeAjuste(Icones.info, t("Taxas, código auditável e versão")) { Navegacao.abrir { TelaSobre() } }
        }
    }
}

// MARK: Carteiras

/** A origem de uma carteira, embaixo do nome. */
private fun origemDaCarteira(carteira: Carteira): String = when (carteira.origem) {
    "created" -> t("%lld palavras", carteira.palavras ?: 12)
    "importedPhrase" -> t("Importada com a senha da carteira")
    "importedEnvelope" -> t("Importada de envelope")
    else -> t("Só observar")
}

@Composable
fun TelaDeCarteiras() {
    val estado = App.estado
    val escopo = rememberCoroutineScope()
    // A linha com o apagar a mostra, e a carteira no popup de apagar.
    var aberta by remember { mutableStateOf<String?>(null) }
    var apagando by remember { mutableStateOf<Carteira?>(null) }
    val ordem = rememberOrdemDasCarteiras(estado.carteiras)
    Subtela(t("Carteiras"), rola = ordem.arrastando == null) {
        GrupoDeAjustes(Modifier.padding(top = Espaco.md)) {
            ordem.ordem.forEachIndexed { indice, carteira ->
                val esta = ordem.arrastando == carteira.id
                LinhaQueApaga(carteira.id, aberta, { aberta = it }, { apagando = carteira }, Modifier.zIndex(if (esta) 1f else 0f)) {
                Row(
                    Modifier.fillMaxWidth().height(Altura.linha).arrastavel(ordem, carteira, indice)
                        .background(if (esta) Paleta.trilho else Paleta.corpo)
                        .clickable { Navegacao.abrir { AjustesDaCarteira(carteira.id) } }.padding(horizontal = Espaco.md),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
                ) {
                    GlifoDaCarteira(carteira, 32.dp, selecionada = true, simples = true)
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(carteira.nome, style = estilo(Tipo.linha), color = Paleta.tinta, maxLines = 1)
                        val emDia = carteira.temCopia || carteira.observacao
                        Text(
                            if (emDia) origemDaCarteira(carteira) else if (carteira.palavrasConfirmadas) t("Passphrase não conferida") else t("Palavras não confirmadas"),
                            style = estilo(Tipo.nota), color = if (emDia) Paleta.tintaSuave else Paleta.cautela,
                        )
                    }
                    Icone(Icones.avancar, Paleta.tintaApagada, tamanho = 13.dp)
                }
                }
            }
        }
        if (ordem.ordem.size > 1) {
            Text(t("Segure uma carteira e arraste para mudar a ordem."), style = estilo(Tipo.nota), color = Paleta.tintaApagada,
                 modifier = Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.xs))
        }
        BotaoSecundario(t("Adicionar carteira"), Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.lg)) {
            Navegacao.cobrir { AdicionarCarteira(primeira = false) { Navegacao.fechar() } }
        }
    }
    apagando?.let { carteira ->
        TelaDeRemover(carteira) { confirmou ->
            apagando = null
            if (confirmou) escopo.launch { RemocaoDeCarteira.remover(carteira) }
        }
    }
}

/** "17/10": o dia, como a regiao escreve. */
private fun dia(data: Date): String {
    val padrao = android.text.format.DateFormat.getBestDateTimePattern(Formato.locale, "ddMM")
    return java.text.SimpleDateFormat(padrao, Formato.locale).format(data)
}

/** S2: uma carteira. */
@Composable
fun AjustesDaCarteira(id: String) {
    val escopo = rememberCoroutineScope()
    val contexto = LocalContext.current
    val carteira = App.estado.carteiras.firstOrNull { it.id == id }
    var nome by remember { mutableStateOf(carteira?.nome ?: "") }
    var removendo by remember { mutableStateOf(false) }
    // Passou a espera da conferencia dos Enderecos ao abrir (ate 3 s): a rede ainda nao lida tambem mostra o endereco, com o
    // aviso, e a conferencia repete enquanto a tela estiver aberta (decisao do dono, 29/11/2026), como no iOS.
    var esperou by remember(id) { mutableStateOf(false) }
    LaunchedEffect(id) {
        val atual = App.estado.carteiras.firstOrNull { it.id == id }
        if (atual != null && atual.temCopia && !atual.observacao) {
            app.escalibur.wallet.ui.carteira.conferirNaoLidas(id) { esperou = true }
        }
    }
    if (carteira == null) {
        Subtela("") {}
        return
    }

    fun renomear() {
        val limpo = nome.filter { !it.isISOControl() && Character.getType(it) != Character.FORMAT.toInt() }.trim().take(40)
        if (limpo.isEmpty() || limpo == carteira.nome) return
        escopo.launch { runCatching { App.aplicar(Api.objeto("carteira.renomear", JSONObject().put("id", carteira.id).put("nome", limpo))) } }
    }

    fun revelar() { Navegacao.cobrir { FluxoDeRevelar(carteira, copia = !carteira.palavrasConfirmadas) { Navegacao.fechar() } } }

    Subtela("") {
        Box(Modifier.padding(horizontal = Espaco.margem)) {
            BasicTextField(
                nome, { nome = it.take(40) }, singleLine = true, textStyle = estilo(Tipo.titulo).copy(color = Paleta.tinta),
                cursorBrush = SolidColor(Paleta.acento),
                keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Sentences, imeAction = ImeAction.Done),
                keyboardActions = KeyboardActions(onDone = { renomear() }),
                modifier = Modifier.fillMaxWidth().onFocusChanged { if (!it.isFocused) renomear() },
            )
        }
        if (carteira.observacao) {
            // Os ajustes da carteira so de observacao (pedido do dono, 17/12/2026, como no iOS `ObservedWalletContent`, no lugar
            // do aviso ambar que tomava a tela): a cena do olho sobre o cofre sem chave, o que ela e e o que nao e.
            Column(
                Modifier.fillMaxWidth().padding(horizontal = Espaco.margem).padding(top = Espaco.md).semantics(mergeDescendants = true) {},
                horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(Espaco.xs),
            ) {
                app.escalibur.wallet.ui.comp.ObservadaDePixels(Modifier.size(200.dp, 156.dp))
                Text(t("Só observa. Não envia."), style = estilo(Tipo.cabecalho), color = Paleta.tinta, textAlign = TextAlign.Center,
                     modifier = Modifier.padding(top = Espaco.xs))
                Text(t("Este app não tem a chave deste endereço. Você acompanha o saldo e o que chega, mas nada sai por aqui."),
                     style = estilo(Tipo.corpo), color = Paleta.tintaSuave, textAlign = TextAlign.Center)
            }
        }
        if (!carteira.observacao) {
            SecaoDeAjustes(t("Cópias")) {
                LinhaDeAjuste(
                    Icones.documento, t("Papel"),
                    if (carteira.palavrasConfirmadas) carteira.copiaConfirmadaEm?.let { t("confirmado em %@", dia(it)) } ?: t("importada") else t("não confirmado"),
                    corDoValor = if (carteira.palavrasConfirmadas) Paleta.tintaSuave else Paleta.cautela,
                ) { revelar() }
                if (carteira.temPassphrase) {
                    LinhaDeAjuste(
                        Icones.chave, t("Passphrase"),
                        carteira.passphraseConferidaEm?.let { t("conferida em %@", dia(it)) } ?: t("não conferida"),
                        corDoValor = if (carteira.passphraseConfirmada) Paleta.tintaSuave else Paleta.cautela,
                    ) { if (carteira.passphraseConfirmada) revelar() else Navegacao.cobrir { CopiaAgora(carteira) } }
                }
                if (carteira.palavras != null) {
                    LinhaDeAjuste(Icones.envelope, t("Envelope Escalibur"), carteira.envelopeLacradoEm?.let { t("lacrado em %@", dia(it)) } ?: t("nenhum")) {
                        Navegacao.cobrir { FluxoDeLacrar(carteira) }
                    }
                }
            }
            // O "Pedir a passphrase para enviar" saiu (05/11/2026): sem a passphrase no cofre, toda assinatura da
            // carteira com passphrase a pede, e nao ha o que desligar.
            carteira.vistaEm?.let {
                NotaDeAjuste(t("Última vez que a senha da carteira foi exibida: %@.", Formato.relativo(it, naFrase = true)))
            }
            GrupoDeAjustes(Modifier.padding(top = Espaco.lg)) {
                LinhaDeAjuste(Icones.carteiraContorno, t("Ver a senha da carteira")) { revelar() }
                if (carteira.palavras != null) {
                    LinhaDeAjuste(Icones.cadeado, t("Baixar a senha criptografada")) { Navegacao.cobrir { FluxoDeLacrar(carteira) } }
                    // A base e sempre a carteira de sempre (revisao de seguranca de 26/10/2026).
                    if (!carteira.temPassphrase) {
                        LinhaDeAjuste(Icones.chave, t("Abrir ou criar com passphrase")) { Navegacao.abrir { FluxoDaCarteiraComPassphrase(carteira) } }
                    }
                }
            }
        }
        if (!carteira.temCopia && !carteira.observacao) {
            SecaoDeAjustes(t("Endereços")) {
                LinhaDeAjuste(
                    Icones.alerta,
                    if (carteira.palavrasConfirmadas) t("Confira a passphrase para ver os endereços") else t("Grave as palavras para ver os endereços"),
                    corDoTitulo = Paleta.cautela,
                ) { Navegacao.cobrir { CopiaAgora(carteira) } }
            }
        } else {
            // A so de observacao nao tem conferencia de abertura: a espera nao conta para ela (como no iOS).
            val esperouAqui = esperou || carteira.observacao
            SecaoDeAjustes(t("Endereços")) {
                // Sem nenhuma rede que este app conheca, a lista nao fica vazia embaixo do titulo: diz que nao ha e o que fazer.
                if (carteira.observacao && carteira.contas.none { Redes.rede(it.first) != null }) {
                    Column(Modifier.fillMaxWidth().padding(Espaco.md).semantics(mergeDescendants = true) {}, verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(t("Nenhum endereço"), style = estilo(Tipo.linha), color = Paleta.tinta)
                        Text(t("Esta carteira não tem endereço em nenhuma rede deste app. Para observar, remova e adicione o endereço de novo."),
                             style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                    }
                }
                for ((rede, endereco) in carteira.contas) {
                    val info = Redes.rede(rede) ?: continue
                    if (info.familia == "tron" && carteira.tronOutraChave) {
                        LinhaDeAjuste(Icones.falha, t("Tron: controlada por outra chave"), corDoTitulo = Paleta.baixa, seta = false)
                        continue
                    }
                    // Outra chave ou contrato no controle nesta rede, nesta carteira ou em outra com o mesmo endereco: o endereco tambem
                    // nao copia (auditoria 8; a outra carteira desde 15/11/2026), como no iOS.
                    if (rede in carteira.outroControle || rede in carteira.marcadaEmOutra) {
                        LinhaDeAjuste(Icones.falha, t("%@: outra chave no controle", info.nome), corDoTitulo = Paleta.baixa, seta = false)
                        continue
                    }
                    // A rede ainda nao lida para outra chave no controle: o endereco copia depois da conferencia, ou da espera sem
                    // resposta (decisao do dono, 29/11/2026), como no iOS.
                    if (rede in carteira.naoLidas && (!esperouAqui || rede in App.estado.redesDesligadas)) {
                        // A rede desligada nao e conferida: diz isso, em vez de "ainda nao conferida" para sempre (15/11/2026), como no iOS.
                        if (rede in App.estado.redesDesligadas) LinhaDeAjuste(Icones.ampulheta, info.nome, valor = t("Desligada"), seta = false)
                        else LinhaDeAjuste(Icones.ampulheta, t("%@: ainda não conferida", info.nome), seta = false)
                        continue
                    }
                    Row(
                        Modifier.fillMaxWidth().heightIn(min = Altura.linha).clickable {
                            // Conferido no nucleo na hora do toque, na carteira gravada (rodada 8 da auditoria 8).
                            escopo.launch {
                                if (app.escalibur.wallet.ui.carteira.enderecoParaCopiar(carteira.id, listOf(rede), esperouAqui) != endereco) return@launch
                                // A so de observar pela copia comum, nunca pela do Receber, que trata o endereco como do dono.
                                if (carteira.observacao) Transferencia.copiar(contexto, endereco)
                                else Transferencia.copiarEndereco(contexto, endereco, carteira.id, rede)
                                Avisos.mostrar(t("Endereço copiado."))
                            }
                        }.padding(horizontal = Espaco.md),
                        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
                    ) {
                        SeloDaRede(info.id, info.coingecko, 24.dp, Paleta.corpo)
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(info.nome, style = estilo(Tipo.nota), color = Paleta.tinta)
                            Text(Formato.endereco(endereco, 8, 6), style = estilo(Tipo.monoPequeno), color = Paleta.tintaSuave)
                            if (rede in carteira.naoLidas) app.escalibur.wallet.ui.carteira.AvisoSemConferencia()
                        }
                        Icone(Icones.copiar, Paleta.tintaApagada, tamanho = 13.dp)
                    }
                }
            }
            if (carteira.observacao) {
                // O endereco observado nao e do dono: o aviso de golpe fica, numa linha, antes de qualquer copia valer como
                // deposito (revisao de 02/12/2026; uma linha so desde 17/12/2026, como no iOS).
                app.escalibur.wallet.ui.comp.Faixa(
                    app.escalibur.wallet.ui.comp.TipoDeFaixa.cautela, t("Se alguém pediu para você observar um endereço e depositar nele, é golpe."),
                    Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.md), simples = true,
                )
            }
        }
        if (carteira.observacao) {
            // O remover como linha, no peso do "Esquecer este aparelho" da carteira fria (como no iOS), com o que acontece embaixo.
            GrupoDeAjustes(Modifier.padding(top = Espaco.xl)) {
                Row(
                    Modifier.fillMaxWidth().heightIn(min = Altura.linhaCompacta).clickable(role = Role.Button) { removendo = true }.padding(horizontal = Espaco.md),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
                ) {
                    Box(Modifier.width(28.dp), contentAlignment = Alignment.Center) { Icone(Icones.lixeira, Paleta.baixa, tamanho = 21.dp) }
                    Text(t("Remover deste celular"), style = estilo(Tipo.corpo), color = Paleta.baixa, modifier = Modifier.weight(1f))
                }
            }
            NotaDeAjuste(RemocaoDeCarteira.aviso(carteira), cor = Paleta.tintaSuave)
        } else {
            BotaoDestrutivo(t("Remover deste celular"), Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.xl)) { removendo = true }
        }
    }

    if (removendo) {
        TelaDeRemover(carteira) { confirmou ->
            removendo = false
            if (confirmou) escopo.launch { if (RemocaoDeCarteira.remover(carteira)) Navegacao.fechar() }
        }
    }
}

// MARK: Redes

@Composable
fun TelaDeRedes() {
    val escopo = rememberCoroutineScope()
    val desligadas = App.estado.redesDesligadas
    Subtela(t("Redes")) {
        Text(t("Para ler saldos, cotações e enviar, o app fala direto com nós públicos de cada rede, de empresas diferentes. Não existe servidor da Escalibur no meio."),
             style = estilo(Tipo.corpo), color = Paleta.tintaSuave, modifier = Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.md))
        GrupoDeAjustes(Modifier.padding(top = Espaco.md)) {
            for (rede in Redes.todas) {
                LinhaComInterruptor(null, rede.nome, rede.id !in desligadas, inicio = { SeloDaRede(rede.id, rede.coingecko, 24.dp, Paleta.corpo) }) { ligada ->
                    escopo.launch { runCatching { App.aplicar(Api.objeto("ajustes.rede", JSONObject().put("rede", rede.id).put("ligada", ligada))) } }
                }
            }
        }
    }
}

// MARK: Sobre

@Composable
fun TelaSobre() {
    val contexto = LocalContext.current
    var documento by remember { mutableStateOf<DocumentoLegal?>(null) }
    Subtela(t("Sobre")) {
        Column(Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.margem), verticalArrangement = Arrangement.spacedBy(Espaco.lg)) {
            Column(verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                Text(t("Taxas"), style = estilo(Tipo.cabecalho), color = Paleta.tinta)
                Text(t("A Escalibur não cobra taxa sobre envios, recebimentos, trocas ou ordens. Você paga só a taxa da rede e, nas trocas, a do provedor, que já vem dentro do valor que você recebe."),
                     style = estilo(Tipo.corpo), color = Paleta.tintaSuave)
            }
            Column(verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                Text(t("Código auditável"), style = estilo(Tipo.cabecalho), color = Paleta.tinta)
                Text(t("Todo o código que guarda chaves, assina e fala com as redes é publicado para quem quiser auditar, linha por linha. As bibliotecas de criptografia são compiladas a partir do código-fonte, e cada versão delas é conferida por uma impressão digital: se alguém trocar uma, a compilação para."),
                     style = estilo(Tipo.corpo), color = Paleta.tintaSuave)
                Text(t("Versão %@ (%@)", BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE.toString()), style = estilo(Tipo.nota), color = Paleta.tintaApagada)
                // O commit de onde este app saiu, gravado pelo gerar-aab.sh, como no iOS.
                if (BuildConfig.COMMIT_DE_ORIGEM.length == 40) {
                    Text(t("Commit %@", BuildConfig.COMMIT_DE_ORIGEM.take(12)), style = estilo(Tipo.nota), color = Paleta.tintaApagada)
                }
                // A auditoria abre no navegador do celular, em outro app: o app nao abre conexao nenhuma.
                BotaoSecundario(t("Auditar o código"), Modifier.padding(top = Espaco.xs), icone = Icones.codigo) {
                    runCatching { contexto.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://escalibur-wallet.github.io/auditoria/"))) }
                }
            }
            Column(verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                Text(t("Preços"), style = estilo(Tipo.cabecalho), color = Paleta.tinta)
                Text(t("Preços e dados de mercado: CoinGecko, com CoinPaprika e OKX de reserva. Os saldos e as transações vêm direto das redes."),
                     style = estilo(Tipo.corpo), color = Paleta.tintaSuave)
            }
        }
        GrupoDeAjustes(Modifier.padding(top = Espaco.lg)) {
            LinhaDeAjuste(Icones.documento, t("Termos de uso")) { documento = DocumentoLegal.termos }
            LinhaDeAjuste(Icones.maoLevantada, t("Política de privacidade")) { documento = DocumentoLegal.privacidade }
        }
    }
    documento?.let { FolhaLegal(it) { documento = null } }
}
