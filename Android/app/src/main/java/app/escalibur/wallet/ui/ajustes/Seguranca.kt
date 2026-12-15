package app.escalibur.wallet.ui.ajustes

import app.escalibur.wallet.ui.comp.TipoDeFaixa
import app.escalibur.wallet.ui.comp.Faixa
import app.escalibur.wallet.ui.tema.Altura
import androidx.compose.ui.unit.dp
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.Alignment
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.clickable
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.fadeOut
import androidx.compose.animation.fadeIn
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.expandVertically
import androidx.compose.animation.AnimatedVisibility
import app.escalibur.wallet.ui.carteira.RemocaoDeCarteira
import app.escalibur.wallet.ui.carteira.TelaDeRemover
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.nucleo.FalhaDoNucleo
import app.escalibur.wallet.ui.App
import app.escalibur.wallet.ui.Autorizacao
import app.escalibur.wallet.ui.Formato
import app.escalibur.wallet.ui.comp.BotaoTerciario
import app.escalibur.wallet.ui.comp.Icone
import app.escalibur.wallet.ui.comp.Icones
import app.escalibur.wallet.ui.pin.AlternarTipoDoPin
import app.escalibur.wallet.ui.pin.EntradaDoPin
import app.escalibur.wallet.ui.pin.TelaDoPin
import app.escalibur.wallet.ui.principal.Navegacao
import app.escalibur.wallet.ui.t
import app.escalibur.wallet.ui.tema.Espaco
import app.escalibur.wallet.ui.tema.Paleta
import app.escalibur.wallet.ui.tema.Tipo
import app.escalibur.wallet.ui.tema.estilo
import kotlinx.coroutines.launch
import org.json.JSONObject

/** O endereco de uma conta EVM (0x e 40 algarismos hexadecimais). */
private val CONTA_EVM = Regex("^0x[0-9a-fA-F]{40}$")

/** S3: Seguranca. */
@Composable
fun TelaDeSeguranca() {
    val escopo = rememberCoroutineScope()
    val estado = App.estado
    var erro by remember { mutableStateOf<String?>(null) }
    var erroDoEndereco by remember { mutableStateOf<String?>(null) }
    /** A carteira na tela de remover. */
    var removendo by remember { mutableStateOf<app.escalibur.wallet.ui.Carteira?>(null) }
    val disponivel = estado.biometriaPronta || estado.biometriaLigada

    // Desligar pede o PIN e a biometria: com ela desligada, o que pedia os dois passa a pedir so
    // o PIN, e quem viu o PIN desligaria aqui antes de ver as palavras.
    fun desligarBiometria() {
        erro = null
        // Com o modo calculadora, a biometria depois do PIN e a porta de entrada: o cofre recusa, e a tela diz antes do PIN.
        if (app.escalibur.wallet.ui.calculadora.ModoCalculadora.ligado) {
            erro = t("Desligue o modo calculadora antes de desligar a biometria: com o modo ligado, a carteira abre com o PIN e a biometria.")
            return
        }
        escopo.launch {
            try {
                Autorizacao.tentando(t("Desligar a biometria"), Autorizacao.Presenca.pinEBiometria) { credencial ->
                    App.aplicar(Api.comSegredo("sessao.desligarBiometria", JSONObject().put("credencial", credencial.json()), *credencial.partes()))
                }
            } catch (falha: FalhaDoNucleo) {
                erro = Autorizacao.mensagemDeRecusa(falha) ?: t("Não foi possível mudar agora.")
            }
            App.recarregar()
        }
    }

    removendo?.let { carteira ->
        TelaDeRemover(carteira) { confirmou ->
            removendo = null
            if (confirmou) escopo.launch { RemocaoDeCarteira.remover(carteira) }
        }
    }
    Subtela(t("Segurança")) {
        if (estado.espera > 0) Faixa(TipoDeFaixa.cautela, mensagemDaEspera(estado.espera), Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.md))
        // Na ordem do iOS: o PIN, o Super Security, o Safe Keyboard, a biometria (escondida no Super Security, que ja a
        // inclui) e o bloqueio; depois a carteira com passphrase e o apagar.
        GrupoDeAjustes(Modifier.padding(top = Espaco.md)) {
            LinhaDeAjuste(Icones.gradeDoPin, t("Mudar o PIN")) { Navegacao.cobrir { TrocarPin() } }
            LinhaDeAjuste(Icones.escudoCadeado, t("Super Security"), if (estado.reforcado) t("Ligado") else t("Desligado")) { Navegacao.abrir { TelaDoSuperSecurity() } }
            LinhaDeAjuste(Icones.teclado, "Safe Keyboard", if (estado.tecladoProprio) t("Ligado") else t("Desligado")) { Navegacao.abrir { TelaDoSafeKeyboard() } }
            if (!estado.reforcado) {
                LinhaComInterruptor(Icones.digital, t("Biometria"), estado.biometriaLigada, habilitado = disponivel) { ligar ->
                    if (ligar) Navegacao.cobrir { LigarBiometria() } else desligarBiometria()
                }
            }
            LinhaDeAjuste(Icones.cadeadoGirando, t("Bloquear o app"), rotuloDoBloqueio(estado.autoTravar)) { Navegacao.abrir { BloquearApp() } }
            // A conferencia sob demanda da delegacao EIP-7702, com a remocao por rede (pedido do dono, 08/12/2026), como no iOS:
            // so na carteira com conta EVM.
            if (estado.carteira?.contas?.any { CONTA_EVM.matches(it.second) } == true) {
                LinhaDeAjuste(Icones.documento, t("Contratos instalados na carteira")) { Navegacao.abrir { TelaDeContratosInstalados() } }
            }
        }
        NotaDeAjuste(
            erro ?: if (disponivel) t("Com a biometria ligada, ver as palavras, lacrar um envelope e remover carteira pedem o PIN e a biometria. Depois de reiniciar o celular, a biometria só volta a valer depois do PIN digitado uma vez.")
            else t("Para usar a biometria aqui, cadastre uma digital ou o rosto nas configurações do celular."),
            cor = if (erro == null) Paleta.tintaApagada else Paleta.baixa,
        )
        // O modo calculadora, perto de "Bloquear o app" (projeto, parte B).
        GrupoDeAjustes(Modifier.padding(top = Espaco.lg)) { LinhaDoModoCalculadora() }
        NotaDeAjuste(t("A Escalibur abre como uma calculadora. Para entrar, o PIN e depois =."))
        // Conferir o endereco em todo envio (pedido do dono, 23/10/2026): desligada de fabrica, sempre
        // ligada no Super Security, e desligar pede o PIN, como o Safe Keyboard.
        GrupoDeAjustes(Modifier.padding(top = Espaco.lg)) {
            LinhaComInterruptor(Icones.escudo, t("Conferir o endereço em todo envio"), estado.conferirEndereco, habilitado = !estado.reforcado) { ligar ->
                erroDoEndereco = null
                escopo.launch { erroDoEndereco = gravarConferenciaDoEndereco(ligar) }
            }
        }
        NotaDeAjuste(
            erroDoEndereco ?: if (estado.reforcado) t("No Super Security, a conferência do endereço fica sempre ligada.")
            else t("Todo envio para fora das suas carteiras pede os 6 últimos caracteres do endereço de destino, ou o nome inteiro de uma conta NEAR, lidos de onde você copiou."),
            cor = if (erroDoEndereco == null) Paleta.tintaApagada else Paleta.baixa,
        )
        estado.carteira?.takeIf { !it.observacao && !it.temPassphrase }?.let { carteira ->
            GrupoDeAjustes(Modifier.padding(top = Espaco.lg)) {
                LinhaDeAjuste(Icones.chave, t("Passphrase")) { Navegacao.abrir { FluxoDaCarteiraComPassphrase(carteira) } }
            }
            NotaDeAjuste(t("Outra carteira, aberta pela senha de %@ com uma passphrase que só você sabe.", carteira.nome))
        }
        // No lugar do "Apagar depois de PINs errados", que foi para "Bloquear o app": apagar deste
        // celular a carteira aberta, com a tela e a confirmacao de sempre (pedido do dono, 24/10/2026).
        estado.carteira?.let { carteira ->
            GrupoDeAjustes(Modifier.padding(top = Espaco.lg)) {
                LinhaDeAjuste(Icones.lixeira, t("Apagar carteira deste celular")) { removendo = carteira }
            }
        }
        // A troca da chave de protecao parou no teto de falhas: uma linha, sem botao (nada se perdeu, e uma versao nova do
        // Android tenta de novo), como no iOS (07/12/2026).
        if (estado.trocaDaChaveParada) {
            Text(t("A troca da chave de proteção não terminou neste aparelho."), style = estilo(Tipo.nota), color = Paleta.tintaApagada,
                 modifier = Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.lg))
        }
        // A protecao extra do cofre no teto de falhas: a mesma linha do iOS, no mesmo lugar, sem botao e sem alarme.
        if (estado.protecaoExtraParada) {
            Text(t("A proteção extra do cofre ainda não foi ligada neste aparelho."), style = estilo(Tipo.nota), color = Paleta.tintaApagada,
                 modifier = Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.lg))
        }
        Text(if (estado.reforcado) t("Super Security: abrir o app e todo envio, troca e ordem pedem o PIN e a biometria.")
             else t("Todo envio, troca e ordem pede a biometria ou o PIN."), style = estilo(Tipo.nota), color = Paleta.tintaSuave,
             modifier = Modifier.padding(horizontal = Espaco.margem).padding(top = Espaco.lg))
    }
}

/**
 * Liga na hora; desligar tira uma barreira e pede o PIN, como o Safe Keyboard. No primeiro minuto
 * depois de ligar, o nucleo desliga sem o PIN (pedido do dono, 24/10/2026). Devolve o erro para mostrar.
 */
private suspend fun gravarConferenciaDoEndereco(ligada: Boolean): String? = runCatching {
    if (ligada) App.aplicar(Api.objeto("ajustes.conferirEndereco", JSONObject().put("ligada", true)))
    else if (runCatching { App.aplicar(Api.objeto("ajustes.conferirEndereco", JSONObject().put("ligada", false))) }.isFailure) {
        Autorizacao.tentando(t("Desligar a conferência do endereço"), Autorizacao.Presenca.pin) { credencial ->
            App.aplicar(Api.comSegredo("ajustes.conferirEndereco", JSONObject().put("ligada", false).put("credencial", credencial.json()), *credencial.partes()))
        }
    }
}.exceptionOrNull()?.let { Autorizacao.mensagemDeRecusa(it) ?: t("Não foi possível salvar. Tente de novo.") }

/** Ligar a biometria: o PIN, e depois ela mesma, para a chave nascer presa a ela. */
@Composable
internal fun LigarBiometria() {
    val escopo = rememberCoroutineScope()
    val entrada = remember { EntradaDoPin(App.estado.pinDigitos, App.estado.pinCodigo) }
    var trabalhando by remember { mutableStateOf(false) }
    BackHandler { entrada.limpar(); Navegacao.fechar() }
    TelaDoPin(
        titulo = if (entrada.codigo) t("Confirme com o código") else t("Confirme com o PIN"), subtitulo = t("Para ligar a biometria."), entrada = entrada, trabalhando = trabalhando,
        aoCompletar = {
            val pin = entrada.tirar()
            trabalhando = true
            escopo.launch {
                try {
                    App.aplicar(Api.comSegredo("sessao.ligarBiometria", JSONObject().put("motivo", t("Confirme a biometria para ligar")), pin))
                    Navegacao.fechar()
                } catch (falha: FalhaDoNucleo) {
                    entrada.falhar(when (falha.codigo) {
                        "cofre.pinErrado" -> Autorizacao.mensagemDePinErrado(falha)
                        "cofre.espera" -> t("Tentativas demais. Tente de novo em %@.", Formato.duracao(falha.segundos))
                        "cofre.cancelled" -> t("A biometria não confirmou. Ela continua desligada.")
                        "cofre.wiped" -> Autorizacao.mensagemDeRecusa(falha) ?: ""
                        else -> t("Não foi possível ligar a biometria agora.")
                    })
                    App.recarregar()
                } finally {
                    trabalhando = false
                }
            }
        },
    ) {
        BotaoTerciario(t("Cancelar")) { entrada.limpar(); Navegacao.fechar() }
    }
}

/** Mudar o PIN: o atual, o novo e a repeticao. Antes do ponto sem volta, o atual continua valendo. */
@Composable
private fun TrocarPin() {
    val escopo = rememberCoroutineScope()
    val entrada = remember { EntradaDoPin(App.estado.pinDigitos, App.estado.pinCodigo) }
    var passo by remember { mutableIntStateOf(0) }
    var atual by remember { mutableStateOf<ByteArray?>(null) }
    var novo by remember { mutableStateOf<ByteArray?>(null) }
    var trabalhando by remember { mutableStateOf(false) }
    // A tela que sai leva o PIN atual e o novo zerados (05/11/2026). Os digitos de cada passo zeram ao sair do app
    // (`EntradaDoPin.limparTodas`).
    androidx.compose.runtime.DisposableEffect(Unit) { onDispose { atual?.fill(0); novo?.fill(0) } }

    fun cancelar() {
        atual?.fill(0)
        novo?.fill(0)
        entrada.limpar()
        Navegacao.fechar()
    }

    fun seguir() {
        val pin = entrada.tirar()
        when (passo) {
            0 -> {
                atual = pin
                passo = 1
                // O novo comeca no tipo do atual: quem ja usa letras e numeros continua nelas (o botao troca).
                if (App.estado.pinCodigo) entrada.escolherCodigo() else entrada.usarTamanhos(setOf(6), false)
            }
            1 -> {
                novo = pin
                passo = 2
            }
            else -> {
                val escolhido = novo ?: return
                val mesmo = java.security.MessageDigest.isEqual(escolhido, pin)
                pin.fill(0)
                if (!mesmo) {
                    escolhido.fill(0)
                    novo = null
                    passo = 1
                    entrada.falhar(t("Os dois não conferem. Escolha de novo."))
                    return
                }
                val pinAtual = atual ?: return
                trabalhando = true
                escopo.launch {
                    try {
                        val credencial = JSONObject().put("tipo", if (App.estado.reforcado) "reforcado" else "pin").put("motivo", t("Mudar o PIN"))
                        App.aplicar(Api.comSegredo("sessao.trocarPIN", JSONObject().put("credencial", credencial), pinAtual, escolhido))
                        atual = null
                        novo = null
                        Navegacao.fechar()
                    } catch (falha: FalhaDoNucleo) {
                        atual = null
                        novo = null
                        passo = 0
                        entrada.usarTamanhos(App.estado.pinDigitos, App.estado.pinCodigo)
                        val codigoAtual = App.estado.pinCodigo
                        entrada.falhar(when (falha.codigo) {
                            "cofre.pinErrado" -> if (codigoAtual) t("O código atual não confere.") else t("O PIN atual não confere.")
                            "cofre.espera" -> t("Tentativas demais. Tente de novo em %@.", Formato.duracao(falha.segundos))
                            "cofre.malformedPIN" -> if (codigoAtual) t("O código atual não confere.") else t("O PIN precisa ter 4 ou 6 números.")
                            // No Android a guarda do slot do PIN nunca liga; o texto existe para a recusa nao sair generica.
                            "cofre.postQuantumHeld" -> t("Não dá para trocar o PIN agora. A proteção extra do cofre parou neste aparelho. O PIN atual continua valendo. Atualize o app e tente de novo.")
                            else -> Autorizacao.mensagemDeRecusa(falha) ?: t("Não foi possível trocar. O PIN atual continua valendo.")
                        })
                        App.recarregar()
                    } finally {
                        trabalhando = false
                    }
                }
            }
        }
    }

    BackHandler { cancelar() }
    TelaDoPin(
        titulo = if (entrada.codigo) listOf(t("Digite o código atual"), t("Escolha o novo código"), t("Repita o novo código"))[passo]
        else listOf(t("Digite o PIN atual"), t("Escolha o novo PIN"), t("Repita o novo PIN"))[passo],
        subtitulo = if (passo == 1) {
            if (entrada.codigo) t("Para saldo alto, use 10 caracteres ou mais.")
            else if (entrada.tamanho == 4) t("Quatro dígitos são mais fáceis de adivinhar que seis. Não use o PIN da tela do celular: quem rouba o celular geralmente já viu esse código.")
            else t("Não use o PIN da tela do celular: quem rouba o celular geralmente já viu esse código.")
        } else null,
        entrada = entrada, trabalhando = trabalhando, aoCompletar = { seguir() },
    ) {
        // PIN de 4 digitos so com StrongBox (decisao do dono, 07/11/2026); o codigo com letras e numeros, opcional (07/12/2026).
        if (passo == 1) AlternarTipoDoPin(entrada, ofereceQuatro = app.escalibur.wallet.nucleo.Cofre.strongBoxConhecido() == 1)
        BotaoTerciario(t("Cancelar")) { cancelar() }
    }
}

/**
 * O prazo de "Bloquear o app" (decisao do dono de 26/11/2026, o `AutoLockPolicy` do iOS): "Assim que sair do app", 10 e 30
 * segundos, 1 e 2 minutos, e os 5 e 10 minutos de quem ja escolheu antes. Com o modo calculadora o nucleo so oferece os cinco
 * primeiros, e o prazo gravado maior vale como 2 minutos.
 */
fun rotuloDoBloqueio(segundos: Int): String = when {
    segundos <= 0 -> t("Assim que sair do app")
    segundos < 30 -> t("Depois de 10 segundos")
    segundos < 60 -> t("Depois de 30 segundos")
    segundos < 120 -> t("Depois de 1 minuto")
    segundos < 300 -> t("Depois de 2 minutos")
    segundos < 600 -> t("Depois de 5 minutos")
    else -> t("Depois de 10 minutos")
}

private fun motivoDoBloqueio(segundos: Int): String = when (segundos) {
    0 -> t("Bloquear o app ao sair dele")
    10 -> t("Bloquear o app depois de 10 segundos")
    30 -> t("Bloquear o app depois de 30 segundos")
    60 -> t("Bloquear o app depois de 1 minuto")
    120 -> t("Bloquear o app depois de 2 minutos")
    300 -> t("Bloquear o app depois de 5 minutos")
    else -> t("Bloquear o app depois de 10 minutos")
}

/** A nota embaixo das opcoes de bloquear, na tela propria e na do modo calculadora. */
fun notaDoBloqueio(): String =
    t("A tela do celular bloqueada tranca o app na hora, sempre. Com um tempo maior, quem pegar o celular nesse tempo encontra a carteira aberta. Encurtar vale na hora. Alongar pede o PIN.")

/**
 * As opcoes de "Bloquear o app", na tela propria e na do modo calculadora: o mesmo ajuste. Encurtar so reduz a janela de quem
 * pega o celular destravado; alongar amplia, e pede o PIN. `aoErrar` recebe a recusa (ou nulo, ao tentar de novo).
 */
@Composable
internal fun EscolhasDoBloqueio(modifier: Modifier = Modifier, aoErrar: (String?) -> Unit) {
    val escopo = rememberCoroutineScope()
    val atual = App.estado.autoTravar
    GrupoDeAjustes(modifier) {
        for (segundos in App.estado.prazos) {
            LinhaDeEscolha(rotuloDoBloqueio(segundos), segundos == atual) {
                if (segundos == atual) return@LinhaDeEscolha
                aoErrar(null)
                escopo.launch {
                    try {
                        if (segundos < atual) {
                            App.aplicar(Api.objeto("ajustes.autoTravar", JSONObject().put("segundos", segundos)))
                        } else {
                            Autorizacao.tentando(motivoDoBloqueio(segundos), Autorizacao.Presenca.pin) { credencial ->
                                App.aplicar(Api.comSegredo("ajustes.autoTravar", JSONObject().put("segundos", segundos).put("credencial", credencial.json()), *credencial.partes()))
                            }
                        }
                    } catch (falha: FalhaDoNucleo) {
                        aoErrar(Autorizacao.mensagemDeRecusa(falha) ?: t("Não foi possível salvar. Tente de novo."))
                    }
                }
            }
        }
    }
}

@Composable
internal fun BloquearApp() {
    var erro by remember { mutableStateOf<String?>(null) }
    Subtela(t("Bloquear o app")) {
        EscolhasDoBloqueio(Modifier.padding(top = Espaco.md)) { erro = it }
        NotaDeAjuste(erro ?: notaDoBloqueio(), cor = if (erro == null) Paleta.tintaApagada else Paleta.baixa)
        // O apagar depois de PINs errados mora aqui, junto do bloqueio (pedido do dono, 24/10/2026).
        ApagarDepois(Modifier.padding(top = Espaco.lg))
    }
}

fun rotuloDoApagar(limite: Int?): String = limite?.let { t("Depois de %lld erros", it) } ?: t("Nunca")

/**
 * Quantos PINs errados apagam as carteiras deste celular, ou nunca. Mora em "Bloquear o app" e abre ali
 * mesmo, embaixo da linha, em vez de outra tela (pedido do dono, 24/10/2026). Qualquer mudanca pede o
 * PIN: ligar e uma forma de destruir as carteiras errando de proposito; desligar tira a barreira.
 */
@Composable
private fun ApagarDepois(modifier: Modifier = Modifier) {
    val escopo = rememberCoroutineScope()
    var erro by remember { mutableStateOf<String?>(null) }
    var aberta by remember { mutableStateOf(false) }
    val giro by animateFloatAsState(if (aberta) 180f else 0f, label = "seta")
    val estado = App.estado
    val opcoes: List<Int?> = listOf<Int?>(null) + estado.opcoesDeApagar
    // O modo calculadora pausa o apagar no app inteiro; a escolha fica guardada.
    val pausado = estado.apagarPausado || app.escalibur.wallet.ui.calculadora.ModoCalculadora.ligado
    Column(modifier) {
        GrupoDeAjustes {
            Row(
                Modifier.fillMaxWidth().heightIn(min = Altura.linhaCompacta).clickable { aberta = !aberta }.padding(horizontal = Espaco.md),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Espaco.sm),
            ) {
                Box(Modifier.width(28.dp), contentAlignment = Alignment.Center) { Icone(Icones.lixeira, Paleta.tintaSuave, tamanho = 21.dp) }
                Text(t("Apagar depois de PINs errados"), style = estilo(Tipo.corpo), color = Paleta.tinta, modifier = Modifier.weight(1f))
                Text(if (pausado) t("Pausado") else rotuloDoApagar(estado.apagarDepois), style = estilo(Tipo.nota), color = Paleta.tintaSuave)
                Icone(Icones.abaixo, Paleta.tintaApagada, tamanho = 13.dp, modifier = Modifier.graphicsLayer { rotationZ = giro })
            }
            AnimatedVisibility(aberta, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
                Column {
                    for (opcao in opcoes) {
                        LinhaDeEscolha(rotuloDoApagar(opcao), opcao == estado.apagarDepois) {
                            if (opcao == estado.apagarDepois) return@LinhaDeEscolha
                            erro = null
                            val motivo = opcao?.let { t("Apagar depois de %lld PINs errados", it) } ?: t("Nunca apagar por PINs errados")
                            escopo.launch {
                                try {
                                    Autorizacao.tentando(motivo, Autorizacao.Presenca.pin) { credencial ->
                                        val corpo = JSONObject().put("credencial", credencial.json())
                                        if (opcao != null) corpo.put("limite", opcao)
                                        App.aplicar(Api.comSegredo("ajustes.apagarDepois", corpo, *credencial.partes()))
                                    }
                                } catch (falha: FalhaDoNucleo) {
                                    erro = if (falha.codigo.startsWith("ajustes.semCopia:")) t("Confirme a cópia de %@ antes de ligar.", falha.codigo.removePrefix("ajustes.semCopia:"))
                                           else Autorizacao.mensagemDeRecusa(falha) ?: t("Não foi possível mudar agora. Tente de novo.")
                                }
                            }
                        }
                    }
                }
            }
        }
        if (pausado) NotaDeAjuste(t("Pausado enquanto o modo calculadora estiver ligado. A escolha abaixo volta a valer quando você desligar o modo."))
        if (aberta || erro != null) NotaDeAjuste(
            erro ?: t("Contra quem pega o celular e tenta adivinhar o PIN. Depois do número escolhido de PINs errados seguidos, este celular apaga as carteiras; só a senha de cada carteira ou um envelope traz de volta. Mudar pede o PIN."),
            cor = if (erro == null) Paleta.tintaApagada else Paleta.baixa,
        )
    }
}
