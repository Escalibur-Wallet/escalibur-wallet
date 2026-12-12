package app.escalibur.wallet.ui.ajustes

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.requiredSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.escalibur.wallet.R
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.nucleo.FalhaDoNucleo
import app.escalibur.wallet.ui.App
import app.escalibur.wallet.ui.Autorizacao
import app.escalibur.wallet.ui.calculadora.CaraDaCalculadora
import app.escalibur.wallet.ui.calculadora.IconeDaCalculadora
import app.escalibur.wallet.ui.calculadora.ModoCalculadora
import app.escalibur.wallet.ui.calculadora.Visor
import app.escalibur.wallet.ui.comp.BotaoPrimario
import app.escalibur.wallet.ui.comp.BotaoSecundario
import app.escalibur.wallet.ui.comp.BotaoTerciario
import app.escalibur.wallet.ui.comp.Icone
import app.escalibur.wallet.ui.comp.Icones
import app.escalibur.wallet.ui.comp.SeloDaCarteira
import app.escalibur.wallet.ui.comp.TelaComBarra
import app.escalibur.wallet.ui.principal.Navegacao
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Altura
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Letra
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Raio
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import app.escalibur.wallet.vigias.Vigia
import kotlinx.coroutines.launch
import org.json.JSONObject

/**
 * A linha "Modo calculadora" em Seguranca (o `CalculatorModeRow` do iOS): desligado, abre as telas de explicacao e o ligar;
 * ligado, os ajustes do modo e o desligar (projeto, parte B; adendo; ESPECIFICACAO.md §3).
 */
@Composable
fun LinhaDoModoCalculadora() {
    val ligado = ModoCalculadora.ligado
    val valor = when {
        ligado -> t("Ligado")
        App.estado.pinCodigo -> t("Indisponível")
        else -> t("Desligado")
    }
    LinhaDeAjuste(Icones.maisBarraMenos, t("Modo calculadora"), valor) {
        if (ligado) Navegacao.abrir { AjustesDoModoCalculadora() } else Navegacao.cobrir { ExplicacaoDoModoCalculadora(soLeitura = false) }
    }
}

/** As etapas antes de ligar ("n de 6"). `soLeitura`: o "Como funciona" do modo ligado, sem a escolha do icone e sem ligar. */
private enum class Etapa { modo, muda, icone, entrar, visivel, cuidados }

/** Por que ligar foi recusado antes do PIN. */
/** `codigo`: o codigo com letras no lugar do PIN (07/12/2026); a calculadora so digita numeros. */
private enum class RecusaDoLigar { semCadastro, semBiometria, superSecurity, codigo }

/**
 * As seis etapas antes de ligar: o modo, o que muda, a escolha do icone, como voltar para a carteira, o que nao fica
 * escondido, e os cuidados com o botao de ligar. O que muda no Android esta escrito no texto: o nome no lancador vira
 * Calculadora, e o icone troca quando o dono sai do app.
 */
@Composable
fun ExplicacaoDoModoCalculadora(soLeitura: Boolean) {
    val escopo = rememberCoroutineScope()
    val contexto = LocalContext.current
    val etapas = if (soLeitura) listOf(Etapa.modo, Etapa.muda, Etapa.entrar, Etapa.visivel, Etapa.cuidados) else Etapa.entries
    var etapa by remember { mutableStateOf(Etapa.modo) }
    var icone by remember { mutableStateOf(ModoCalculadora.Icone.laranja) }
    var erro by remember { mutableStateOf<String?>(null) }
    var trabalhando by remember { mutableStateOf(false) }
    var ligou by remember { mutableStateOf(false) }
    val indice = etapas.indexOf(etapa).coerceAtLeast(0)

    fun recusar(qual: RecusaDoLigar) = Navegacao.folha(media = true) { FolhaDaRecusaDoLigar(qual) }

    /**
     * Ligar exige a biometria: celular sem digital nem rosto cadastrados, ou com a biometria desligada no app, nao liga
     * (decisao do dono 7). No Android, o Super Security ligado tambem recusa (o nucleo explica em Calculadora.swift).
     */
    fun ligar() {
        erro = null
        val estado = App.estado
        // Com o codigo de letras, o modo fica indisponivel, com a explicacao; nada muda sozinho.
        if (estado.pinCodigo) return recusar(RecusaDoLigar.codigo)
        if (estado.reforcado) return recusar(RecusaDoLigar.superSecurity)
        if (estado.biometriaDoSistema == "semCadastro" || estado.biometriaDoSistema == "indisponivel") return recusar(RecusaDoLigar.semCadastro)
        if (!estado.biometriaLigada) return recusar(RecusaDoLigar.semBiometria)
        val escolhido = icone
        trabalhando = true
        escopo.launch {
            try {
                val feito = Autorizacao.tentando(t("Para ligar o modo calculadora."), Autorizacao.Presenca.pinEBiometria) { credencial ->
                    App.aplicar(Api.comSegredo("calculadora.ligar", JSONObject().put("credencial", credencial.json()), *credencial.partes()))
                    true
                }
                if (feito != true) return@launch
                // O icone que nao liga desfaz a marca, so com o recibo deste ligar: o modo nunca fica meio ligado.
                if (!ModoCalculadora.usarIcone(escolhido)) {
                    runCatching { App.aplicar(Api.objeto("calculadora.desfazer")) }
                    erro = t("O celular não trocou o ícone agora. Nada mudou; tente de novo.")
                    return@launch
                }
                ModoCalculadora.contarAoNucleo()
                // Os avisos ja na gaveta saem, e a conferencia de fundo sai da agenda.
                Vigia.limparGaveta()
                Vigia.agendar(contexto, false)
                ligou = true
            } catch (falha: FalhaDoNucleo) {
                when (falha.codigo) {
                    "cofre.biometryNotEnabled" -> recusar(RecusaDoLigar.semBiometria)
                    "calculadora.comSuperSecurity" -> recusar(RecusaDoLigar.superSecurity)
                    "cofre.calculatorNeedsDigitPIN" -> recusar(RecusaDoLigar.codigo)
                    else -> erro = Autorizacao.mensagemDeRecusa(falha) ?: t("Não foi possível ligar agora. Nada mudou; tente de novo.")
                }
            } finally {
                trabalhando = false
            }
        }
    }

    if (ligou) {
        ModoCalculadoraLigado(icone)
        return
    }
    BackHandler { if (indice == 0) Navegacao.fechar() else etapa = etapas[indice - 1] }
    Column(Modifier.fillMaxSize().background(Paleta.vazio).statusBarsPadding().navigationBarsPadding()) {
        Box(Modifier.fillMaxWidth().heightIn(min = Altura.barra)) {
            Box(
                Modifier.align(Alignment.CenterStart).padding(start = Espaco.xs).size(Altura.toque)
                    .clickable(remember { MutableInteractionSource() }, indication = null, role = Role.Button) {
                        if (indice == 0) Navegacao.fechar() else etapa = etapas[indice - 1]
                    }
                    .semantics { contentDescription = t("Voltar") },
                contentAlignment = Alignment.Center,
            ) { Icone(Icones.voltar, Paleta.tinta, tamanho = 20.dp) }
            Text(t("%lld de %lld", indice + 1, etapas.size), style = estilo(Tipo.corpo), color = Paleta.tintaApagada, modifier = Modifier.align(Alignment.Center))
        }
        Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(bottom = Espaco.lg)) {
            when (etapa) {
                Etapa.modo -> {
                    Ilustracao { MiniaturaDaCalculadora(icone) }
                    Titulo(t("Modo calculadora"))
                    Paragrafo(t("Quando ligado, a Escalibur abre como uma calculadora que faz contas de verdade. A carteira fica atrás dela, e só você sabe como entrar."))
                }
                Etapa.muda -> {
                    Ilustracao {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                            IconeDoLancador("Escalibur") { SeloDaCarteira(60.dp) }
                            Icone(Icones.setaDireita, Paleta.tintaMorta, tamanho = 16.dp)
                            IconeDoLancador(stringResource(R.string.calculadora)) { IconeDaCalculadora(icone, 60.dp) }
                        }
                    }
                    Titulo(t("O que muda"))
                    Linhas(listOf(
                        Icones.maisBarraMenos to t("O ícone do app vira uma calculadora, com o nome Calculadora. Ele troca quando você sai do app; se não aparecer na tela inicial, ponha a calculadora lá pela lista de apps."),
                        Icones.sinoRiscado to t("As notificações param: nada de aviso de recebimento, alerta de preço ou ordem."),
                        Icones.cadeado to t("Ao sair do app, ele trava e volta como calculadora. Ligar o modo muda o bloqueio para “Assim que sair do app”; depois dá para escolher outro tempo. Com a tela do celular bloqueada, ele trava na hora, sempre."),
                    ))
                }
                Etapa.icone -> {
                    Titulo(t("Escolha o ícone"))
                    Paragrafo(t("Ele aparece na tela inicial e na lista de apps no lugar do ícone da Escalibur. Dá para trocar depois, com o modo ligado."))
                    GradeDeIcones(icone, Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.base)) { icone = it }
                }
                Etapa.entrar -> {
                    Ilustracao {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                            Ladrilho {
                                Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                                    Row(horizontalArrangement = Arrangement.spacedBy(5.dp)) { repeat(6) { Box(Modifier.size(8.dp).clip(CircleShape).background(Paleta.tinta)) } }
                                    Text(t("PIN"), style = estilo(Tipo.rotulo), color = Paleta.tintaSuave)
                                }
                            }
                            Icone(Icones.setaDireita, Paleta.tintaMorta, tamanho = 14.dp)
                            Ladrilho { Text("=", style = TextStyle(fontSize = 34.sp, fontFamily = Letra.familia(FontWeight.Light, 34f)), color = Paleta.tinta) }
                            Icone(Icones.setaDireita, Paleta.tintaMorta, tamanho = 14.dp)
                            Ladrilho {
                                Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                                    Icone(Icones.digital, Paleta.tinta, tamanho = 30.dp)
                                    Text(t("Biometria"), style = estilo(Tipo.rotulo), color = Paleta.tintaSuave)
                                }
                            }
                        }
                    }
                    Titulo(t("Como voltar para a carteira"))
                    Paragrafo(t("Abra a calculadora e digite o seu PIN antes de qualquer outra tecla. Toque em =. Depois confirme com a biometria."))
                    Paragrafo(t("Se errar um dígito, saia do app e volte: a calculadora só aceita o PIN como a primeira coisa digitada."))
                    Paragrafo(t("Na calculadora, um PIN errado nunca apaga a carteira e não mostra aviso: ela só mostra o número. Só o primeiro número digitado ao abrir a calculadora pode contar como tentativa. As contas que vêm depois nunca contam como erro. Depois de alguns erros seguidos, a calculadora ignora o PIN por um tempo, também sem aviso: 5 segundos, depois 15, depois 1 minuto, e o tempo cresce a cada erro. Enquanto o modo calculadora estiver ligado, o apagar depois de erros fica pausado. Ele volta a valer quando você desligar o modo."))
                }
                Etapa.visivel -> {
                    Ilustracao { MiniaturaDaTelaInicial(icone) }
                    Titulo(t("O que não fica escondido"))
                    Paragrafo(t("O nome Escalibur Wallet continua nas configurações do celular (Apps, Notificações, Bateria e Armazenamento), na Google Play e no nome do pacote do app. Quem conhece este truque sabe onde olhar. O modo atrapalha uma olhada rápida. Ele não esconde o app de quem procura de verdade."))
                }
                Etapa.cuidados -> {
                    Ilustracao {
                        Ladrilho(112.dp) {
                            Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
                                Icone(Icones.digital, Paleta.tinta, tamanho = 36.dp)
                                Text(t("24 h"), style = estilo(Tipo.linha), color = Paleta.tintaSuave)
                            }
                        }
                    }
                    Titulo(t("Cuidados"))
                    Linhas(listOf(
                        Icones.digital to t("Se a biometria do celular mudar ou for apagada, a carteira só abre pela calculadora 24 horas depois, com o PIN."),
                        Icones.olho to t("Quem olha por cima vê os números que você digita."),
                        Icones.alertaContorno to t("Com um serviço de acessibilidade que não veio com o celular ligado, a Escalibur abre fechada, com o nome dela, no lugar da calculadora."),
                        Icones.setaQueDesce to t("Para desligar: entre na carteira, Ajustes, Segurança, Modo calculadora."),
                    ))
                    erro?.let { Text(it, style = estilo(Tipo.nota), color = Paleta.baixa, modifier = Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.sm)) }
                }
            }
        }
        Column(Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.sm, bottom = Espaco.xs), verticalArrangement = Arrangement.spacedBy(Espaco.xxs),
               horizontalAlignment = Alignment.CenterHorizontally) {
            if (etapa == Etapa.cuidados) {
                if (soLeitura) {
                    BotaoPrimario(t("Concluído")) { Navegacao.fechar() }
                } else {
                    BotaoPrimario(t("Ligar o modo calculadora"), carregando = trabalhando) { ligar() }
                    BotaoTerciario(t("Agora não")) { Navegacao.fechar() }
                }
            } else {
                BotaoPrimario(t("Continuar")) { etapa = etapas[indice + 1] }
            }
        }
    }
}

/** A recusa antes do PIN, na folha (a `refusalSheet` do iOS), com o caminho para resolver. */
@Composable
private fun FolhaDaRecusaDoLigar(qual: RecusaDoLigar) {
    val (titulo, texto) = when (qual) {
        RecusaDoLigar.semCadastro -> t("Cadastre uma digital ou o rosto nas configurações do celular antes de ligar.") to
            t("Para usar a biometria aqui, cadastre uma digital ou o rosto nas configurações do celular.")
        RecusaDoLigar.semBiometria -> t("Ligue a biometria em Ajustes, Segurança, antes de ligar.") to
            t("Na calculadora, o PIN e depois a biometria abrem a carteira.")
        RecusaDoLigar.codigo -> t("O modo calculadora precisa do PIN de números") to
            t("A calculadora só digita números, e o seu código não é um PIN de 4 ou 6 números. Para usar o modo, troque antes por um PIN de números em Ajustes, Segurança, Mudar o PIN.")
        RecusaDoLigar.superSecurity -> t("Desligue o Super Security antes de ligar.") to
            t("No Android, a calculadora só confere o PIN antes da biometria guardando um teste do PIN fora do Super Security. Com root no celular, esse teste deixaria adivinhar o PIN sem a sua biometria, e o Super Security existe para impedir isso.")
    }
    val contexto = LocalContext.current
    Column(Modifier.fillMaxWidth().padding(horizontal = Espaco.margem).padding(top = Espaco.lg), verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
        Text(titulo, style = estilo(Tipo.cabecalho), color = Paleta.tinta)
        Text(texto, style = estilo(Tipo.corpo), color = Paleta.tintaSuave)
        if (qual == RecusaDoLigar.semCadastro) {
            // O cadastro da biometria forte (a que o cofre exige), e sem ele as configuracoes de seguranca. A folha fecha antes; o
            // app no fundo trava pelas regras de sempre.
            BotaoPrimario(t("Abrir as configurações"), Modifier.padding(top = Espaco.md)) {
                Navegacao.fechar()
                abrirCadastroDaBiometria(contexto)
            }
            BotaoSecundario(t("Entendi")) { Navegacao.fechar() }
        } else {
            BotaoPrimario(t("Entendi"), Modifier.padding(top = Espaco.md)) { Navegacao.fechar() }
        }
    }
}

/** O cadastro de biometria forte do sistema (o app pede Android 11+), ou as configuracoes de seguranca quando ele nao existe ou falha. */
private fun abrirCadastroDaBiometria(contexto: android.content.Context) {
    val cadastro = runCatching {
        contexto.startActivity(
            android.content.Intent(android.provider.Settings.ACTION_BIOMETRIC_ENROLL)
                .putExtra(android.provider.Settings.EXTRA_BIOMETRIC_AUTHENTICATORS_ALLOWED,
                          android.hardware.biometrics.BiometricManager.Authenticators.BIOMETRIC_STRONG)
                .addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK),
        )
    }
    if (cadastro.isFailure) {
        runCatching {
            contexto.startActivity(android.content.Intent(android.provider.Settings.ACTION_SECURITY_SETTINGS)
                .addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK))
        }
    }
}

/** Depois de ligar: o resumo, e o atalho para sair e ver a calculadora. */
@Composable
private fun ModoCalculadoraLigado(escolhido: ModoCalculadora.Icone) {
    val estado = App.estado
    val escopo = rememberCoroutineScope()
    val icone = ModoCalculadora.escolhido ?: escolhido
    BackHandler { Navegacao.fechar() }
    Column(Modifier.fillMaxSize().background(Paleta.vazio).statusBarsPadding().navigationBarsPadding()) {
        Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(bottom = Espaco.lg)) {
            Box(Modifier.fillMaxWidth().heightIn(min = 150.dp), contentAlignment = Alignment.Center) {
                IconeDoLancador(stringResource(R.string.calculadora)) { IconeDaCalculadora(icone, 60.dp) }
            }
            Titulo(t("Modo calculadora ligado"))
            Paragrafo(t("Quando você sair do app, ele trava e volta como calculadora."))
            GrupoDeAjustes(Modifier.padding(top = Espaco.xxs)) {
                LinhaDeAjuste(Icones.gradeDoPin, t("Para entrar"), t("PIN e depois ="), seta = false)
                LinhaDeAjuste(Icones.sinoRiscado, t("Notificações"), t("Pausadas"), seta = false)
                LinhaDeAjuste(Icones.cadeadoGirando, t("Bloquear o app"), rotuloDoBloqueio(estado.autoTravar), seta = false)
                LinhaDoIcone(icone, seta = false, acao = null)
            }
            NotaDeAjuste(t("O ícone da calculadora aparece quando você sai do app. Se ele não estiver na tela inicial, procure Calculadora na lista de apps."))
        }
        Column(Modifier.padding(horizontal = Espaco.margem).padding(bottom = Espaco.xs), verticalArrangement = Arrangement.spacedBy(Espaco.xxs),
               horizontalAlignment = Alignment.CenterHorizontally) {
            BotaoPrimario(t("Concluído")) { Navegacao.fechar() }
            BotaoTerciario(t("Sair e ver a calculadora")) {
                Navegacao.fechar()
                escopo.launch { runCatching { App.aplicar(Api.objeto("sessao.travar")) } }
            }
        }
    }
}

/** O modo ligado: o icone, o tempo de bloquear (o mesmo ajuste de "Bloquear o app"), como funciona e o desligar (adendo, 3). */
@Composable
fun AjustesDoModoCalculadora() {
    val escopo = rememberCoroutineScope()
    val contexto = LocalContext.current
    var erro by remember { mutableStateOf<String?>(null) }
    var erroDoBloqueio by remember { mutableStateOf<String?>(null) }
    var trabalhando by remember { mutableStateOf(false) }

    fun desligar() {
        erro = null
        trabalhando = true
        escopo.launch {
            try {
                val feito = Autorizacao.tentando(t("Confirme com o PIN e a biometria para desligar."), Autorizacao.Presenca.pinEBiometria) { credencial ->
                    App.aplicar(Api.comSegredo("calculadora.desligar", JSONObject().put("credencial", credencial.json()), *credencial.partes()))
                    true
                }
                if (feito != true) return@launch
                // O icone da Escalibur volta ja; as calculadoras saem do lancador quando o dono deixa o app.
                ModoCalculadora.voltarAoNormal()
                ModoCalculadora.contarAoNucleo()
                Vigia.atualizarAgenda(contexto)
                Navegacao.fechar()
            } catch (falha: FalhaDoNucleo) {
                erro = Autorizacao.mensagemDeRecusa(falha) ?: t("Não foi possível desligar agora. O modo continua ligado.")
            } finally {
                trabalhando = false
            }
        }
    }

    TelaComBarra({ Navegacao.fechar() }, titulo = t("Modo calculadora"), rodape = {
        BotaoSecundario(t("Desligar o modo calculadora"), ligado = !trabalhando) {
            Navegacao.folha(media = true) { FolhaDeDesligar { desligar() } }
        }
    }) { espaco ->
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(espaco).padding(bottom = Espaco.lg)) {
            GrupoDeAjustes(Modifier.padding(top = Espaco.md)) {
                LinhaDeAjuste(Icones.maisBarraMenos, t("Modo calculadora"), t("Ligado"), seta = false)
                LinhaDoIcone(ModoCalculadora.icone, seta = true) { Navegacao.abrir { TrocarIconeDaCalculadora() } }
            }
            NotaDeAjuste(t("A Escalibur abre como calculadora. Para entrar, digite o PIN, toque em = e confirme com a biometria."))
            Text(t("Bloquear o app"), style = estilo(Tipo.nota), color = Paleta.tintaSuave,
                 modifier = Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.lg, bottom = Espaco.xs))
            EscolhasDoBloqueio { erroDoBloqueio = it }
            NotaDeAjuste(erroDoBloqueio ?: notaDoBloqueio(), cor = if (erroDoBloqueio == null) Paleta.tintaApagada else Paleta.baixa)
            GrupoDeAjustes(Modifier.padding(top = Espaco.lg)) {
                LinhaDeAjuste(Icones.lista, t("Como funciona")) { Navegacao.cobrir { ExplicacaoDoModoCalculadora(soLeitura = true) } }
            }
            erro?.let { NotaDeAjuste(it, cor = Paleta.baixa, modifier = Modifier.padding(top = Espaco.xs)) }
        }
    }
}

/** A confirmacao de desligar, na folha. */
@Composable
private fun FolhaDeDesligar(aoDesligar: () -> Unit) {
    Column(Modifier.fillMaxWidth().padding(horizontal = Espaco.margem).padding(top = Espaco.lg), verticalArrangement = Arrangement.spacedBy(Espaco.xs)) {
        Text(t("Desligar o modo calculadora?"), style = estilo(Tipo.cabecalho), color = Paleta.tinta)
        Text(t("A Escalibur volta a abrir com a tela de PIN, e o ícone e o nome voltam ao normal quando você sair do app. Os avisos voltam como estavam. O apagar depois de erros volta a valer, se estava ligado."),
             style = estilo(Tipo.corpo), color = Paleta.tintaSuave)
        Column(Modifier.padding(top = Espaco.md), verticalArrangement = Arrangement.spacedBy(Espaco.xxs), horizontalAlignment = Alignment.CenterHorizontally) {
            BotaoPrimario(t("Desligar")) {
                Navegacao.fechar()
                aoDesligar()
            }
            BotaoTerciario(t("Cancelar")) { Navegacao.fechar() }
        }
    }
}

/** Trocar o icone com o modo ligado, sem desligar. O novo aparece quando o dono sai do app. */
@Composable
private fun TrocarIconeDaCalculadora() {
    var escolha by remember { mutableStateOf(ModoCalculadora.icone) }
    var erro by remember { mutableStateOf<String?>(null) }
    TelaComBarra({ Navegacao.fechar() }, titulo = t("Ícone"), rodape = {
        BotaoPrimario(t("Usar este ícone")) {
            if (ModoCalculadora.usarIcone(escolha)) Navegacao.fechar()
            else erro = t("O celular não trocou o ícone agora. Nada mudou; tente de novo.")
        }
    }) { espaco ->
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(espaco)) {
            Text(t("Escolha o ícone"), style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.xs))
            GradeDeIcones(escolha, Modifier.padding(horizontal = Espaco.margem).padding(top = 18.dp)) { escolha = it }
            NotaDeAjuste(erro ?: t("O ícone da calculadora aparece quando você sai do app. Se ele não estiver na tela inicial, procure Calculadora na lista de apps."),
                         cor = if (erro == null) Paleta.tintaApagada else Paleta.baixa, modifier = Modifier.padding(top = Espaco.sm))
        }
    }
}

/** A linha "Icone": o desenho pequeno, o nome e, nos ajustes, a seta. */
@Composable
private fun LinhaDoIcone(icone: ModoCalculadora.Icone, seta: Boolean, acao: (() -> Unit)?) {
    Row(
        Modifier.fillMaxWidth().heightIn(min = Altura.linhaCompacta).then(if (acao != null) Modifier.clickable(onClick = acao) else Modifier)
            .padding(horizontal = Espaco.md),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
    ) {
        Box(Modifier.width(28.dp), contentAlignment = Alignment.Center) { IconeDaCalculadora(icone, 26.dp) }
        Text(t("Ícone"), style = estilo(Tipo.corpo), color = Paleta.tinta, modifier = Modifier.weight(1f))
        Text(icone.nome, style = estilo(Tipo.nota), color = Paleta.tintaSuave)
        if (seta) Icone(Icones.avancar, Paleta.tintaApagada, tamanho = 13.dp)
    }
}

/** A grade 2 x 2 dos quatro icones (ESPECIFICACAO.md §3): a escolhida com o contorno cinza (pedido do dono, 29/11/2026). */
@Composable
private fun GradeDeIcones(selecao: ModoCalculadora.Icone, modifier: Modifier = Modifier, aoEscolher: (ModoCalculadora.Icone) -> Unit) {
    Column(modifier, verticalArrangement = Arrangement.spacedBy(12.dp)) {
        for (par in ModoCalculadora.Icone.entries.chunked(2)) {
            Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                for (opcao in par) {
                    val escolhida = opcao == selecao
                    val forma = RoundedCornerShape(12.dp)
                    Column(
                        Modifier.weight(1f).clip(forma).background(Paleta.corpo)
                            .border(if (escolhida) 2.dp else 1.dp, if (escolhida) Paleta.tintaApagada else Paleta.borda, forma)
                            .clickable(role = Role.Button) { aoEscolher(opcao) }
                            .semantics { contentDescription = opcao.nome; selected = escolhida }
                            .padding(top = 20.dp, bottom = 16.dp),
                        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        IconeDaCalculadora(opcao, 84.dp)
                        Text(opcao.nome, style = TextStyle(fontSize = 15.sp, fontFamily = Letra.familia(FontWeight.SemiBold, 15f), fontWeight = FontWeight.SemiBold),
                             color = Paleta.tinta)
                    }
                }
            }
        }
    }
}

/** A calculadora em miniatura, para a primeira tela da explicacao. */
@Composable
private fun MiniaturaDaCalculadora(icone: ModoCalculadora.Icone) {
    val forma = RoundedCornerShape(22.dp)
    Box(Modifier.size(136.dp, 294.dp).clip(forma).border(1.dp, Paleta.borda, forma).clearAndSetSemantics {}, contentAlignment = Alignment.Center) {
        Box(Modifier.requiredSize(390.dp, 844.dp).graphicsLayer { scaleX = 0.3487f; scaleY = 0.3487f }) {
            CaraDaCalculadora(Visor.zero, icone, miniatura = true)
        }
    }
}

/** Um pedaco da tela inicial do Android: o icone novo com o nome Calculadora embaixo, entre icones genericos. */
@Composable
private fun MiniaturaDaTelaInicial(icone: ModoCalculadora.Icone) {
    Row(
        Modifier.clip(RoundedCornerShape(18.dp)).background(Color(0xFF2F343B)).padding(18.dp).clearAndSetSemantics {},
        verticalAlignment = Alignment.Top, horizontalArrangement = Arrangement.spacedBy(18.dp),
    ) {
        IconeGenerico(Color(0xFF6E737A))
        Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp)) {
            IconeDaCalculadora(icone, 60.dp)
            Text(stringResource(R.string.calculadora), style = TextStyle(fontSize = 11.5.sp, fontFamily = Letra.familia(FontWeight.SemiBold, 11.5f)), color = Color(0xFFF5F5F6))
        }
        IconeGenerico(Color(0xFF868B92))
    }
}

@Composable
private fun IconeGenerico(cor: Color) {
    Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Box(Modifier.size(60.dp).clip(RoundedCornerShape(13.4.dp)).background(cor))
        Box(Modifier.size(38.dp, 7.dp).clip(CircleShape).background(Color(0xFF59606A)))
    }
}

@Composable
private fun IconeDoLancador(nome: String, desenho: @Composable () -> Unit) {
    Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp)) {
        desenho()
        Text(nome, style = TextStyle(fontSize = 12.sp, fontFamily = Letra.familia(FontWeight.Normal, 12f)), color = Paleta.tinta)
    }
}

@Composable
private fun Ilustracao(conteudo: @Composable () -> Unit) {
    Box(Modifier.fillMaxWidth().heightIn(min = 200.dp).padding(top = Espaco.base, bottom = Espaco.lg), contentAlignment = Alignment.Center) { conteudo() }
}

@Composable
private fun Titulo(texto: String) {
    Text(texto, style = estilo(Tipo.titulo), color = Paleta.tinta, modifier = Modifier.padding(horizontal = Espaco.margem).padding(bottom = 10.dp))
}

@Composable
private fun Paragrafo(texto: String) {
    Text(texto, style = estilo(Tipo.corpo), color = Paleta.tintaSuave, modifier = Modifier.padding(horizontal = Espaco.margem).padding(bottom = Espaco.sm))
}

@Composable
private fun Linhas(itens: List<Pair<androidx.compose.ui.graphics.vector.ImageVector, String>>) {
    GrupoDeAjustes(Modifier.padding(top = Espaco.xxs)) {
        for ((icone, texto) in itens) {
            Row(Modifier.fillMaxWidth().padding(horizontal = Espaco.md, vertical = 14.dp), horizontalArrangement = Arrangement.spacedBy(Espaco.sm)) {
                Box(Modifier.width(28.dp), contentAlignment = Alignment.Center) { Icone(icone, Paleta.tintaSuave, tamanho = 19.dp) }
                Text(texto, style = estilo(Tipo.corpo), color = Paleta.tinta, modifier = Modifier.weight(1f))
            }
        }
    }
}

@Composable
private fun Ladrilho(lado: Dp = 84.dp, conteudo: @Composable () -> Unit) {
    val forma = RoundedCornerShape(18.dp)
    Box(Modifier.size(lado).clip(forma).background(Paleta.corpo).border(1.dp, Paleta.borda, forma), contentAlignment = Alignment.Center) { conteudo() }
}
