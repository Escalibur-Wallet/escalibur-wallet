package app.escalibur.wallet.vigias

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.icu.text.NumberFormat
import android.os.Build
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.escalibur.wallet.MainActivity
import app.escalibur.wallet.R
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.ui.Formato
import app.escalibur.wallet.ui.Textos
import app.escalibur.wallet.ui.t
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import kotlin.math.abs
import kotlin.math.floor

/**
 * Os avisos sem servidor: alertas de preco, moeda recebida, ordem limite e ponte. O nucleo confere
 * e diz o que aconteceu; aqui viram notificacoes locais, com o texto na lingua e no formato do
 * aparelho. Nenhuma notificacao remota, nenhum token de push.
 *
 * A tela bloqueada: a versao publica de cada uma ("Alerta de preço", "Recebimento") so vale se o
 * dono escondeu o conteudo sensivel nos ajustes do Android, e o padrao do sistema mostra tudo. Por
 * isso o recebimento com valor nunca vai para a tela bloqueada: com o celular travado, sai o texto
 * discreto; destravado, sai com o valor e some da tela bloqueada (VISIBILITY_SECRET). Com um leitor de
 * fora ligado (app de relogio, assistente de notificacoes, servico de acessibilidade), tambem sai o
 * discreto, e o valor que sai some da gaveta em 10 minutos (auditoria de 03/11/2026).
 */
object Vigia {
    private const val TRABALHO = 4107
    /**
     * O Android decide quando roda; isto e so o intervalo pedido. Uma hora: a cada rodada os
     * provedores recebem os enderecos do IP do momento, e 20 minutos davam ate 72 por dia (auditoria
     * de privacidade, 22/10/2026).
     */
    private const val INTERVALO = 60 * 60 * 1000L
    private const val FLEXIBILIDADE = 15 * 60 * 1000L
    /** O lima do icone do app, atras da espada. */
    private const val LIMA = 0xFFE1FF00.toInt()
    private val ETIQUETAS = mapOf(
        "ordens" to Regex("^ordem-limite\\.(executada|24h|prazo)\\.[0-9a-f]{24}$"),
        "recebimentos" to Regex("^recebimento\\.([0-9a-f]{24}|discreto|mais)$"),
        "precos" to Regex("^(preco\\.[a-z0-9._-]+|precos\\.(discreto|mais))$"),
        "pontes" to Regex("^ponte\\.[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$"),
    )
    private val SEQUENCIA_DE_ENDERECO = Regex("[0-9a-fA-F]{40}")

    /** O toque numa notificacao, esperando o app destravar. */
    var pedido by mutableStateOf<Pedido?>(null)

    class Pedido(val moeda: String?, val ordem: String?, val recebimento: Boolean)

    /** A pasta dos arquivos dos avisos: sem backup, fora dos dados cifrados da carteira. */
    fun pasta(contexto: Context) = File(contexto.noBackupFilesDir, "vigias")

    private val canais = listOf("precos", "recebimentos", "ordens", "pontes")

    /**
     * O nome de cada canal nos Ajustes do Android, pelo catalogo, no idioma do app (revisao final de 08/12/2026). Antes o nome ia
     * por uma variavel, que o conferidor dos textos nao ve: tres dos quatro nao tinham traducao e saiam em portugues. O id do
     * canal nao muda; criar de novo o canal com o mesmo id so atualiza o nome.
     */
    private fun nomeDoCanal(canal: String) = when (canal) {
        "precos" -> t("Alertas de preço")
        "recebimentos" -> t("Recebimentos")
        "ordens" -> t("Ordens limite")
        else -> t("Pontes")
    }

    /** O titulo que a tela bloqueada mostra no lugar do conteudo. */
    private fun publico(canal: String) = when (canal) {
        "precos" -> t("Alerta de preço")
        "recebimentos" -> t("Recebimento")
        "ordens" -> t("Ordem limite")
        else -> t("Ponte")
    }

    private fun criarCanais(contexto: Context) {
        val gerente = contexto.getSystemService(NotificationManager::class.java)
        for (id in canais) {
            val canal = NotificationChannel(id, nomeDoCanal(id), NotificationManager.IMPORTANCE_DEFAULT).apply {
                lockscreenVisibility = Notification.VISIBILITY_PRIVATE
            }
            gerente.createNotificationChannel(canal)
        }
    }

    /** O contexto do app, para tirar as notificacoes da gaveta de qualquer tela. */
    private lateinit var aplicativo: Context

    fun iniciar(contexto: Context) {
        aplicativo = contexto.applicationContext
        tirarFormatoAntigo()
    }

    /**
     * Uma vez, depois de atualizar: as notificacoes de ordem ja mostradas pela versao anterior, com o UID ou o resumo
     * sem chave na etiqueta, saem da gaveta (setima passada da auditoria de 03/11/2026).
     */
    private fun tirarFormatoAntigo() {
        val marca = File(aplicativo.noBackupFilesDir, "gaveta.formato-2")
        if (marca.exists()) return
        val gerente = aplicativo.getSystemService(NotificationManager::class.java) ?: return
        runCatching {
            for (mostrada in gerente.activeNotifications) {
                if (mostrada.tag?.startsWith("ordem-limite.") == true) gerente.cancel(mostrada.tag, mostrada.id)
            }
            marca.writeText("")
        }
    }

    /**
     * Carteira removida ou app apagado: as notificacoes ja mostradas saem da gaveta. A de ordem e a de recebimento
     * podem ser da carteira, e a etiqueta de uma versao anterior levava o UID da ordem, com o endereco (sexta passada
     * da auditoria de 03/11/2026, como no iPhone).
     */
    fun limparGaveta() {
        if (!::aplicativo.isInitialized) return
        aplicativo.getSystemService(NotificationManager::class.java)?.cancelAll()
    }

    /** Notificacoes ligadas para o app (e, do Android 13 em diante, a permissao dada). */
    fun permitido(contexto: Context): Boolean {
        val gerente = contexto.getSystemService(NotificationManager::class.java)
        if (!gerente.areNotificationsEnabled()) return false
        return Build.VERSION.SDK_INT < 33 || contexto.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
    }

    /** Ja recusou de vez: so os ajustes do sistema ligam de novo. */
    fun negado(contexto: Context): Boolean = !permitido(contexto)

    /** A pagina de notificacoes do app nos ajustes do Android. */
    fun abrirAjustesDoSistema(contexto: Context) {
        val intencao = Intent(android.provider.Settings.ACTION_APP_NOTIFICATION_SETTINGS)
            .putExtra(android.provider.Settings.EXTRA_APP_PACKAGE, contexto.packageName)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        runCatching { contexto.startActivity(intencao) }
    }

    /**
     * Confere agora e publica o que houver. Nao cancela no meio: o nucleo ja marcou o saldo e o preco
     * vistos, e um aviso descartado aqui nao voltaria.
     */
    suspend fun conferir(contexto: Context, forcar: Boolean = false) = withContext(NonCancellable) {
        // Modo calculadora: nada confere, nada sai, e a conferencia de fundo sai da agenda (o nucleo confere a marca de novo).
        if (app.escalibur.wallet.ui.calculadora.ModoCalculadora.calaAvisos(contexto)) {
            agendar(contexto, false)
            return@withContext
        }
        // Com o app na frente, o nucleo deixa as ordens para depois quando a carteira aberta tem passphrase (revisao de 17/12/2026).
        val naFrente = app.escalibur.wallet.ui.Ciclo.primeiroPlano
        val resposta = runCatching { Api.objeto("vigias.conferir", JSONObject().put("forcar", forcar).put("naFrente", naFrente)) }.getOrNull() ?: return@withContext
        publicar(contexto, resposta.optJSONArray("avisos"))
        agendar(contexto, resposta.optBoolean("agendar"))
    }

    /** Depois de mudar um ajuste: a checagem do segundo plano entra ou sai da agenda. */
    suspend fun atualizarAgenda(contexto: Context) {
        val resposta = runCatching { Api.objeto("vigias.agenda") }.getOrNull() ?: return
        agendar(contexto, resposta.optBoolean("agendar"))
    }

    fun agendar(contexto: Context, ligar: Boolean) {
        val agenda = contexto.getSystemService(JobScheduler::class.java)
        if (!ligar) {
            agenda.cancel(TRABALHO)
            return
        }
        // A agenda da versao anterior (20 minutos) fica persistida: troca pela de agora.
        val pendente = agenda.getPendingJob(TRABALHO)
        if (pendente != null && pendente.intervalMillis == INTERVALO) return
        if (pendente != null) agenda.cancel(TRABALHO)
        val trabalho = JobInfo.Builder(TRABALHO, ComponentName(contexto, ConferenciaDoFundo::class.java))
            .setPeriodic(INTERVALO, FLEXIBILIDADE)
            // Sem exigir rede (pediria mais uma permissao): o aviso de 24 horas da ordem nem precisa
            // dela, e sem rede a conferencia so nao acha nada.
            .setPersisted(true)
            .build()
        runCatching { agenda.schedule(trabalho) }
    }

    fun publicar(contexto: Context, avisos: JSONArray?) {
        if (avisos == null || avisos.length() == 0 || !permitido(contexto)) return
        // A guarda unica antes de todo aviso local (o `CalculatorMode.notificationsAllowed` do iOS): com o modo calculadora
        // ligado, nenhum aviso sai.
        if (app.escalibur.wallet.ui.calculadora.ModoCalculadora.calaAvisos(contexto)) return
        criarCanais(contexto)
        val gerente = contexto.getSystemService(NotificationManager::class.java)
        val travado = contexto.getSystemService(android.app.KeyguardManager::class.java)?.isDeviceLocked ?: true
        for (indice in 0 until avisos.length()) {
            val aviso = avisos.optJSONObject(indice) ?: continue
            val canal = aviso.optString("canal", "precos")
            // A etiqueta vai a todo app com acesso as notificacoes: so o formato fechado de cada canal (a de ordem e a
            // de recebimento sorteadas), o toque da ordem so dizendo que e uma ordem, e nenhuma com 40 hexadecimais
            // seguidos (um endereco); canal desconhecido nao sai (setima e oitava passadas).
            if (ETIQUETAS[canal]?.matches(aviso.optString("id")) != true) continue
            if (canal == "ordens" && aviso.optString("ordem") !in setOf("", "1")) continue
            if (SEQUENCIA_DE_ENDERECO.containsMatchIn(aviso.optString("id"))) continue
            // "Recebeu 10.000 USDT" na tela bloqueada marca o dono como alvo (pentest de 14/10/2026, B1). E um app de
            // relogio, um assistente de notificacoes ou um servico de acessibilidade le a notificacao inteira, mesmo
            // a secreta e a so deste celular: com qualquer um que nao veio com o celular, o valor nao vai, mesmo com
            // "mostrar o valor" ligado (terceira e quarta passadas da auditoria de 03/11/2026).
            val comValor = canal == "recebimentos" && aviso.optString("tipo") in setOf("recebeu", "mais")
            val discreto = comValor && (travado || leitoresDeFora(contexto).isNotEmpty())
            // Ordens e pontes: a visibilidade privada so esconde o texto se o dono pediu isso nos ajustes do Android, e o padrao
            // do sistema mostra tudo com o celular travado ("Sua ordem limite foi executada. O saldo novo ja esta na carteira.").
            // Travado, sai so o nome do aviso, como a previa escondida do iPhone ("Ordem limite", "Ponte"); destravado, sai o
            // texto inteiro e some da tela bloqueada, como o recebimento (pentest de 07/12/2026).
            val reservado = canal == "ordens" || canal == "pontes"
            val (titulo, texto) = when {
                discreto -> t("Entrou moeda na carteira") to t("Abra a Escalibur para ver.")
                reservado && travado -> publico(canal) to t("Abra a Escalibur para ver.")
                else -> textos(aviso)
            }
            val id = aviso.optString("id")
            val publica = soNesteCelular(contexto, canal)
                .setSmallIcon(R.drawable.ic_notificacao)
                .setColor(LIMA)
                .setContentTitle(publico(canal))
                .setLocalOnly(true)
                .build()
            val notificacao = soNesteCelular(contexto, canal)
                .setSmallIcon(R.drawable.ic_notificacao)
                .setColor(LIMA)
                .setContentTitle(titulo)
                .setContentText(texto)
                .setStyle(Notification.BigTextStyle().bigText(texto))
                .setAutoCancel(true)
                // So neste celular: o relogio espelha a notificacao sem olhar a visibilidade, e mostraria o
                // valor no pulso (segunda passada da auditoria de 03/11/2026).
                .setLocalOnly(true)
                .setVisibility(if ((comValor || reservado) && !travado) Notification.VISIBILITY_SECRET else Notification.VISIBILITY_PRIVATE)
                .setPublicVersion(publica)
                // O valor nao fica na gaveta: um leitor ligado depois leria as notificacoes ja postadas.
                .apply { if (comValor && !discreto) setTimeoutAfter(600_000L) }
                .setContentIntent(abrir(contexto, id, aviso))
                .build()
            gerente.notify(id, 0, notificacao)
        }
    }

    /**
     * Quem le a notificacao inteira e nao veio com o celular: o app com acesso as notificacoes, o assistente de
     * notificacoes e o servico de acessibilidade. Lido dos ajustes, sem registrar ouvinte (o trabalho em segundo
     * plano pode nunca ter aberto a tela). Pacote que o app nao consegue ver conta como de fora.
     */
    private fun leitoresDeFora(contexto: Context): List<String> {
        val ajustes = contexto.contentResolver
        fun pacotes(chave: String) = android.provider.Settings.Secure.getString(ajustes, chave).orEmpty().split(':')
            .mapNotNull { android.content.ComponentName.unflattenFromString(it)?.packageName }
        val ligados = (pacotes("enabled_notification_listeners") + pacotes("enabled_notification_assistant") +
                       pacotes(android.provider.Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES)).distinct()
        return ligados.filter { pacote ->
            val info = runCatching { contexto.packageManager.getApplicationInfo(pacote, 0) }.getOrNull()
            info == null || info.flags and android.content.pm.ApplicationInfo.FLAG_SYSTEM == 0
        }
    }

    /**
     * Toda notificacao do app nasce aqui, so neste celular: o relogio espelha a notificacao sem olhar a
     * visibilidade, e mostraria o que ela diz no pulso. O `verificar.sh` recusa outro construtor de notificacao no
     * Kotlin (quinta passada da auditoria de 03/11/2026).
     */
    private fun soNesteCelular(contexto: Context, canal: String): Notification.Builder =
        Notification.Builder(contexto, canal).setLocalOnly(true)

    /** Um segredo so do app, na pasta sem backup, que vai em cada notificacao. */
    @Synchronized
    private fun ficha(contexto: Context): String {
        val arquivo = File(contexto.noBackupFilesDir, "aviso.ficha")
        runCatching { arquivo.readText() }.getOrNull()?.takeIf { it.length == 64 }?.let { return it }
        val nova = ByteArray(32).also { java.security.SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) }
        arquivo.writeText(nova)
        return nova
    }

    /** O toque so abre o app: nenhuma acao na notificacao. Depois do PIN, o app leva ao lugar. */
    private fun abrir(contexto: Context, id: String, aviso: JSONObject): PendingIntent {
        val intencao = Intent(contexto, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            .putExtra("aviso", true)
            .putExtra("aviso.ficha", ficha(contexto))
        if (aviso.optString("canal") == "precos") aviso.optString("moeda").takeIf { it.isNotEmpty() }?.let { intencao.putExtra("aviso.moeda", it) }
        if (aviso.optString("canal") == "ordens") intencao.putExtra("aviso.ordem", aviso.optString("ordem"))
        if (aviso.optString("canal") == "recebimentos") intencao.putExtra("aviso.recebimento", true)
        return PendingIntent.getActivity(contexto, id.hashCode(), intencao, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
    }

    /** O toque que abriu (ou trouxe) o app. */
    fun receber(contexto: Context, intencao: Intent?) {
        if (intencao?.getBooleanExtra("aviso", false) != true) return
        // A MainActivity e exportada: um intent de outro app com "aviso" fechava o fluxo aberto e
        // navegava. So a notificacao daqui leva a ficha.
        val recebida = intencao.getStringExtra("aviso.ficha")?.toByteArray() ?: return
        if (!java.security.MessageDigest.isEqual(recebida, ficha(contexto).toByteArray())) return
        pedido = Pedido(intencao.getStringExtra("aviso.moeda"), intencao.getStringExtra("aviso.ordem"), intencao.getBooleanExtra("aviso.recebimento", false))
        intencao.removeExtra("aviso")
    }

    // MARK: Texto

    /** "R$ 81.000" no nivel inteiro; "R$ 1,10" e "R$ 0,000012" abaixo disso. */
    private fun nivel(valor: Double, unidade: String): String =
        if (valor >= 1 && valor == floor(valor)) Formato.dinheiro(Formato.agrupado(valor, 0), Formato.simboloDaMoeda(unidade))
        else Formato.preco(valor, unidade)

    /** "5,2%", no formato da regiao, sem sinal (o titulo diz se subiu ou caiu). */
    private fun percentual(valor: Double): String =
        NumberFormat.getPercentInstance(Formato.locale).apply { minimumFractionDigits = 1; maximumFractionDigits = 1 }.format(abs(valor) / 100)

    private fun textos(aviso: JSONObject): Pair<String, String> {
        val nome = aviso.optString("nome")
        val unidade = aviso.optString("unidade", "usd")
        fun numero(chave: String): Double? = if (aviso.has(chave) && !aviso.isNull(chave)) aviso.getDouble(chave) else null
        val agora = numero("preco")?.let { t("Agora %@", Formato.preco(it, unidade)) } ?: ""
        val dia = numero("variacao")?.let { t(", %@ em 24 h.", Formato.percentual(it)) } ?: "."
        return when (aviso.optString("canal") to aviso.optString("tipo")) {
            "precos" to "passou" -> t("%@ passou de %@", nome, nivel(numero("nivel") ?: 0.0, unidade)) to agora + dia
            "precos" to "caiu" -> t("%@ caiu abaixo de %@", nome, nivel(numero("nivel") ?: 0.0, unidade)) to agora + dia
            "precos" to "subiu" -> t("%@ subiu %@ em 24 h", nome, percentual(numero("variacao") ?: 0.0)) to "$agora."
            "precos" to "desceu" -> t("%@ caiu %@ em 24 h", nome, percentual(numero("variacao") ?: 0.0)) to "$agora."
            "precos" to "mais" -> t("Mais %lld alertas de preço", aviso.optInt("quantos")) to t("Abra o Mercado para ver.")
            "precos" to "discreto" -> t("Alerta de preço") to t("Abra o app para ver o que mudou.")
            "recebimentos" to "recebeu" -> t("Recebeu %@", aviso.optString("quantia")) to t("Na %@. O saldo novo já está na carteira.", aviso.optString("rede"))
            "recebimentos" to "mais" -> t("Mais %lld recebimentos", aviso.optInt("quantos")) to t("Abra a Atividade para ver.")
            "recebimentos" to "discreto" -> t("Entrou moeda na carteira") to t("Abra a Escalibur para ver.")
            "ordens" to "executada" -> t("Sua ordem limite foi executada") to t("A troca saiu no seu preço. O saldo novo já está na carteira.")
            "ordens" to "executadaGemea" -> t("Sua ordem limite foi executada") to t("A troca saiu no seu preço. A outra ordem do par, na 1inch, pode ter executado também ou ainda valer. Abra a Escalibur para conferir.")
            "ordens" to "gemea1inch" -> t("A ordem da 1inch executou") to t("A outra ordem do par, na CoW, ainda vale. Abra a Escalibur se quiser cancelá-la.")
            // A faixa da 1inch fechou sem prova de execucao (executada, ou cancelada fora deste app): o aviso nao afirma que executou.
            "ordens" to "gemea1inchEncerrada" -> t("A ordem da 1inch foi encerrada na rede") to t("Ela executou, ou foi cancelada fora deste app. A outra ordem do par, na CoW, ainda vale. Abra a Escalibur para conferir.")
            "ordens" to "prazo" -> t("O prazo de uma ordem limite acabou") to t("Abra a Escalibur: se ainda faltar vender, o app pergunta se refaz com o mesmo preço.")
            // A edicao ou renovacao interrompida (o `scheduleEditReminder` do iPhone): sem ativo nem valor.
            // Bug hunt 14: neutro (o aviso e armado antes de a rede provar o cancelamento).
            "ordens" to "edicaoPendente" -> t("Falta criar a ordem nova") to t("Uma ordem que você estava renovando ou mudando ainda não tem a nova. Abra a Escalibur para conferir e criar.")
            "ordens" to "vence24h" -> t("Sua ordem limite vence em 24 horas") to t("Se ela ainda não executou, abra a Escalibur para ver ou mudar o preço.")
            "pontes" to "chegou" -> t("Sua ponte chegou") to t("Conferido na %@. Abra a Escalibur para ver.", aviso.optString("rede"))
            else -> t("Escalibur Wallet") to t("Abra a Escalibur para ver.")
        }
    }
}

/**
 * A checagem do segundo plano, quando o Android deixa: os alertas de preco, o aviso de recebimento
 * e as ordens limite abertas. Nao abre a sessao nem o cofre: le so os arquivos dos avisos.
 */
class ConferenciaDoFundo : JobService() {
    private var trabalho: Job? = null

    override fun onStartJob(parametros: JobParameters): Boolean {
        trabalho = CoroutineScope(Dispatchers.IO).launch {
            runCatching {
                Textos.carregar(applicationContext)
                // Modo calculadora: o fundo nao confere nem volta a agenda. Desligar o modo devolve a agenda.
                if (app.escalibur.wallet.ui.calculadora.ModoCalculadora.calaAvisos(applicationContext)) {
                    Vigia.agendar(applicationContext, false)
                    return@runCatching
                }
                // As chaves de API do mesmo arquivo que a Raiz entrega no `iniciar` (tools/segredos.py): o processo que nasce aqui le
                // a rede sem passar pela Raiz, e os leitores do nucleo guardam a lista de provedores na primeira leitura (pentest
                // de 29/11/2026, L1).
                val segredos = runCatching { applicationContext.assets.open("segredos/segredos.json").use { String(it.readBytes()) } }.getOrNull()
                val preparo = Api.objeto("vigias.preparar", JSONObject().put("pasta", Vigia.pasta(applicationContext).absolutePath)
                    .put("segredos", segredos))
                if (preparo.optBoolean("agendar")) Vigia.conferir(applicationContext, forcar = true)
                else Vigia.agendar(applicationContext, false)
            }
            jobFinished(parametros, false)
        }
        return true
    }

    override fun onStopJob(parametros: JobParameters): Boolean {
        trabalho?.cancel()
        return true
    }
}
