package app.escalibur.wallet.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.escalibur.wallet.nucleo.Api
import org.json.JSONArray
import org.json.JSONObject
import java.util.Date

/** Uma carteira como a interface ve: o que o nucleo devolve em `CarteiraResumo`. */
data class Carteira(
    val id: String,
    val nome: String,
    val observacao: Boolean,
    val palavras: Int?,
    val origem: String,
    val palavrasConfirmadas: Boolean,
    val temCopia: Boolean,
    val temPassphrase: Boolean,
    val passphraseConfirmada: Boolean,
    val tronOutraChave: Boolean,
    /** As redes com outra chave ou contrato no controle (auditoria 8): o endereco nao aparece nem copia. */
    val outroControle: Set<String> = emptySet(),
    /** As redes ainda nao lidas para outra chave no controle: o endereco espera a conferencia para aparecer e copiar (15/11/2026). */
    val naoLidas: Set<String> = emptySet(),
    /** As redes cujo endereco outra carteira deste celular tem marcado: nao aparece nem copia (15/11/2026). */
    val marcadaEmOutra: Set<String> = emptySet(),
    /** Pede a passphrase para mover saldo e para ver as palavras. */
    val pedePassphrase: Boolean,
    /** A carteira com passphrase que esta versao nao confere: ver, lacrar e conferir recusam antes do PIN. */
    val semConferencia: Boolean = false,
    val selecionada: Boolean,
    val digital: String?,
    val contas: List<Pair<String, String>>,
    /** O comeco e o fim de cada endereco, por rede, como o iOS mostra (vem do nucleo). */
    val curtos: Map<String, String> = emptyMap(),
    val copiaConfirmadaEm: Date? = null,
    val passphraseConferidaEm: Date? = null,
    val envelopeLacradoEm: Date? = null,
    val vistaEm: Date? = null,
) {
    fun endereco(rede: String): String? = contas.firstOrNull { it.first == rede }?.second

    /** "bc1qcr8te4…6fyu": o endereco curto da rede, como no iOS. */
    fun curto(rede: String): String? = curtos[rede] ?: endereco(rede)?.let { Formato.endereco(it) }

    companion object {
        fun de(json: JSONObject) = Carteira(
            id = json.getString("id"),
            nome = json.getString("nome"),
            observacao = json.optBoolean("observacao"),
            palavras = if (json.isNull("palavras")) null else json.optInt("palavras"),
            origem = json.optString("origem"),
            palavrasConfirmadas = json.optBoolean("palavrasConfirmadas"),
            temCopia = json.optBoolean("temCopia"),
            temPassphrase = json.optBoolean("temPassphrase"),
            passphraseConfirmada = json.optBoolean("passphraseConfirmada"),
            tronOutraChave = json.optBoolean("tronOutraChave"),
            outroControle = json.optJSONArray("outroControle")?.let { lista -> (0 until lista.length()).map { lista.getString(it) }.toSet() } ?: emptySet(),
            naoLidas = json.optJSONArray("naoLidas")?.let { lista -> (0 until lista.length()).map { lista.getString(it) }.toSet() } ?: emptySet(),
            marcadaEmOutra = json.optJSONArray("marcadaEmOutra")?.let { lista -> (0 until lista.length()).map { lista.getString(it) }.toSet() } ?: emptySet(),
            pedePassphrase = json.optBoolean("pedePassphrase"),
            semConferencia = json.optBoolean("semConferencia"),
            selecionada = json.optBoolean("selecionada"),
            digital = json.optString("digital").takeIf { it.isNotEmpty() && it != "null" },
            contas = json.optJSONArray("contas").objetos().map { it.getString("rede") to it.getString("endereco") },
            curtos = json.optJSONArray("contas").objetos().filter { it.has("curto") }.associate { it.getString("rede") to it.getString("curto") },
            copiaConfirmadaEm = json.data("copiaConfirmadaEm"),
            passphraseConferidaEm = json.data("passphraseConferidaEm"),
            envelopeLacradoEm = json.data("envelopeLacradoEm"),
            vistaEm = json.data("vistaEm"),
        )
    }
}

/** O estado que decide a tela: o `Estado` do nucleo. */
data class EstadoDoApp(
    val fase: String,
    val pinDigitos: Set<Int>,
    val biometriaLigada: Boolean,
    val biometriaDoSistema: String,
    val pedePINDepoisDeReiniciar: Boolean,
    val atraso: Double,
    val erros: Int,
    val reforcado: Boolean,
    val carteiras: List<Carteira>,
    val selecionada: String?,
    val moeda: String,
    val unidade: String,
    val ocultarSaldos: Boolean,
    val autoTravar: Int,
    val tecladoProprio: Boolean,
    val responsabilidade: Int?,
    /** Todo envio para fora das carteiras do app pede os 6 ultimos caracteres do destino (Seguranca); sempre ligado no Super Security. */
    val conferirEndereco: Boolean = false,
    val redesDesligadas: Set<String> = emptySet(),
    /** Apagar as carteiras depois de tantos PINs errados seguidos; nulo, nunca. */
    val apagarDepois: Int? = null,
    val opcoesDeApagar: List<Int> = listOf(5, 10, 15, 20),
    val contatos: Int = 0,
    /** O alerta de seguranca por cima de tudo, quando o nucleo manda. */
    val aviso: JSONObject? = null,
    /** O que falta da espera de "Esperar 24 horas" do Super Security, em segundos. */
    val espera: Double = 0.0,
    /** Os prazos de "Bloquear o app" oferecidos agora (com o modo calculadora, ate 2 minutos). */
    val prazos: List<Int> = listOf(0, 10, 30, 60, 120, 300, 600),
    /** A marca do modo calculadora no cofre: "ligado", "desligado" ou "naoSei". */
    val calculadora: String = "desligado",
    /** O apagar depois de PINs errados pausado pelo modo calculadora (ou pela marca que o cofre nao sabe dizer). */
    val apagarPausado: Boolean = false,
    /** O PIN gravado e o codigo com letras e numeros (07/12/2026): o campo de texto no Safe Keyboard, no lugar do teclado de numeros. */
    val pinCodigo: Boolean = false,
    /** A troca da chave de protecao parou no teto de falhas neste aparelho (07/12/2026): uma linha em Seguranca. */
    val trocaDaChaveParada: Boolean = false,
    /** A protecao extra do cofre parou sem ligar neste aparelho (07/12/2026): outra linha em Seguranca, como no iOS. */
    val protecaoExtraParada: Boolean = false,
) {
    val carteira: Carteira? get() = carteiras.firstOrNull { it.id == selecionada } ?: carteiras.firstOrNull()
    val biometriaPronta: Boolean get() = biometriaDoSistema == "pronta"

    companion object {
        val inicial = EstadoDoApp("carregando", setOf(6), false, "indisponivel", false, 0.0, 0, false, emptyList(), null, "usd", "usd", false, 60, true, null)

        fun de(json: JSONObject): EstadoDoApp {
            val biometria = json.getJSONObject("biometria")
            val ajustes = json.getJSONObject("ajustes")
            return EstadoDoApp(
                fase = json.getString("fase"),
                pinDigitos = json.getJSONArray("pinDigitos").let { lista -> (0 until lista.length()).map { lista.getInt(it) }.toSet() }.ifEmpty { setOf(6) },
                pinCodigo = json.optBoolean("pinCodigo", false),
                trocaDaChaveParada = json.optBoolean("trocaDaChaveParada", false),
                protecaoExtraParada = json.optBoolean("protecaoExtraParada", false),
                biometriaLigada = biometria.getBoolean("ligada"),
                biometriaDoSistema = biometria.getString("sistema"),
                pedePINDepoisDeReiniciar = biometria.getBoolean("pedePINDepoisDeReiniciar"),
                atraso = json.optDouble("atraso", 0.0),
                erros = json.optInt("erros"),
                reforcado = json.optBoolean("reforcado"),
                espera = json.optDouble("espera", 0.0),
                carteiras = json.getJSONArray("carteiras").objetos().map(Carteira::de),
                selecionada = json.optString("selecionada").takeIf { it.isNotEmpty() && it != "null" },
                moeda = ajustes.getString("moeda"),
                unidade = ajustes.getString("unidade"),
                ocultarSaldos = ajustes.getBoolean("ocultarSaldos"),
                autoTravar = ajustes.getInt("autoTravar"),
                tecladoProprio = ajustes.optBoolean("tecladoProprio", true),
                conferirEndereco = ajustes.optBoolean("conferirEndereco"),
                responsabilidade = if (json.isNull("responsabilidade")) null else json.optInt("responsabilidade"),
                redesDesligadas = ajustes.optJSONArray("redesDesligadas").textos().toSet(),
                apagarDepois = if (ajustes.has("apagarDepois") && !ajustes.isNull("apagarDepois")) ajustes.getInt("apagarDepois") else null,
                opcoesDeApagar = ajustes.optJSONArray("opcoesDeApagar")?.let { lista -> (0 until lista.length()).map { lista.getInt(it) } } ?: listOf(5, 10, 15, 20),
                contatos = json.optInt("contatos"),
                aviso = json.optJSONObject("aviso"),
                prazos = ajustes.optJSONArray("prazos")?.let { lista -> (0 until lista.length()).map { lista.getInt(it) } } ?: listOf(0, 10, 30, 60, 120, 300, 600),
                calculadora = json.optJSONObject("calculadora")?.optString("marca")?.takeIf { it.isNotEmpty() } ?: "desligado",
                apagarPausado = json.optJSONObject("calculadora")?.optBoolean("apagarPausado") ?: false,
            )
        }
    }
}

fun JSONArray?.objetos(): List<JSONObject> = if (this == null) emptyList() else (0 until length()).map { getJSONObject(it) }

fun JSONArray?.textos(): List<String> = if (this == null) emptyList() else (0 until length()).map { getString(it) }

/** O estado do app, observado pela interface. Toda resposta do nucleo que traz o estado passa por aqui. */
object App {
    var estado by mutableStateOf(EstadoDoApp.inicial)
        private set

    /**
     * Ocultar os valores vale na hora do toque: a tela anima ja, e o nucleo grava depois. Esperar a
     * ida e volta ao nucleo (cifrar e gravar os metadados) atrasava o olho em segundos, e o estado
     * novo chegava junto com a recomposicao da tela inteira, que comia a animacao: o saldo sumia
     * seco (visto no emulador, 23/10/2026).
     */
    var ocultarJa by mutableStateOf<Boolean?>(null)
    val ocultarSaldos: Boolean get() = ocultarJa ?: estado.ocultarSaldos

    /** Quantas vezes o estado foi aplicado: a leitura que voltou depois de outra (o travar no meio) nao vale (rodada 12). */
    private var geracao = 0

    fun aplicar(json: JSONObject): JSONObject {
        if (json.has("fase") && json.has("biometria")) {
            geracao++
            val novo = EstadoDoApp.de(json)
            // O app foi apagado (a ultima carteira saiu, ou "Esqueci o PIN"): recomeca sem a aba,
            // as telas e o ocultar da sessao de antes.
            if (novo.fase == "onboarding" && estado.fase != "onboarding") {
                app.escalibur.wallet.ui.principal.Navegacao.recomecar()
                ocultarJa = null
                // O modo calculadora sai com tudo (a marca foi no cofre) e o icone da Escalibur volta ao sair do app.
                app.escalibur.wallet.ui.calculadora.ModoCalculadora.esquecer()
                // Toda ida ao onboarding, tambem a do apagar tudo adiado para o destravar, tira da gaveta os avisos da carteira de
                // antes ("Entrou moeda", as ordens), como o iPhone (rodada 16 da auditoria 8).
                app.escalibur.wallet.vigias.Vigia.limparGaveta()
                // As logos baixadas e guardadas tambem saem com tudo.
                app.escalibur.wallet.ui.comp.Logos.apagarDisco()
            }
            // Travou (ou foi apagado): o que estava por cima da carteira fecha agora e nao volta depois do PIN (relato do dono,
            // 10/12/2026). Os dialogos e popups dela somem na hora, antes do quadro em que a carteira sai da arvore (no
            // esmaecer de 150 ms ficavam por cima da tela do PIN), e as folhas e telas cheias saem da navegacao: sem isto,
            // reabriam do comeco depois do PIN, por cima da carteira. As abas e as pilhas de cada aba ficam, como no iPhone.
            // O envio em andamento nao muda: a tela dele ja saia ao travar (`envio.encerrar`), e o que ele transmitiu o
            // nucleo acompanha.
            if (estado.fase == "unlocked" && novo.fase != "unlocked") {
                app.escalibur.wallet.ui.comp.JanelasProprias.travou()
                app.escalibur.wallet.ui.principal.Navegacao.fecharAoTravar()
            } else if (novo.fase == "unlocked" && estado.fase != "unlocked") {
                app.escalibur.wallet.ui.comp.JanelasProprias.destravou()
            }
            estado = novo
        }
        return json
    }

    suspend fun recarregar() {
        // O travar (ou outra resposta) que entrou durante a leitura vale mais que ela: o estado velho nao volta por cima (rodada 12).
        // E le de novo, porque a que entrou pode ter sido montada antes da marca (rodada 13): a releitura feita depois dela nunca e
        // mais velha que ela.
        repeat(3) {
            val antes = geracao
            val json = Api.objeto("estado")
            if (geracao == antes) {
                aplicar(json)
                return
            }
        }
    }
}

/** Uma data do nucleo (milissegundos desde 1970), quando vem. */
fun JSONObject.data(chave: String): Date? = if (has(chave) && !isNull(chave)) Date(getDouble(chave).toLong()) else null
