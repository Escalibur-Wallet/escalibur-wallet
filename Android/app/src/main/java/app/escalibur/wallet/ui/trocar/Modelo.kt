package app.escalibur.wallet.ui.trocar

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.escalibur.wallet.nucleo.Api
import app.escalibur.wallet.nucleo.FalhaDoNucleo
import app.escalibur.wallet.ui.App
import app.escalibur.wallet.ui.objetos
import app.escalibur.wallet.ui.receber.opcional
import app.escalibur.wallet.ui.textos
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.atomic.AtomicInteger

/** Um ativo da troca, como o nucleo descreve (Troca.Estado.Ativo, no Swift). */
class AtivoDaTroca(j: JSONObject) {
    val id: String = j.getString("id")
    val simbolo: String = j.getString("simbolo")
    val nome: String = j.getString("nome")
    val rede: String = j.getString("rede")
    val redeCoingecko: String = j.getString("redeCoingecko")
    val coingecko: String? = j.opcional("coingecko")
    val casas: Int = j.getInt("casas")
    val conferido: Boolean = j.getBoolean("conferido")
    val custom: Boolean = j.getBoolean("custom")
    val preco: Double? = j.duplo("preco")
    /** O nome da rede, escrito na linha da moeda de outra rede na escolha do token. */
    val redeNome: String = j.optString("redeNome")
}

internal fun JSONObject.duplo(chave: String): Double? = if (has(chave) && !isNull(chave)) getDouble(chave) else null

/** O retrato da troca de uma tela, como o nucleo devolve. */
class RetratoDaTroca(json: JSONObject) {
    val numero = json.getInt("numero")
    val moeda: String = json.getString("moeda")
    val pedePassphrase = json.getBoolean("pedePassphrase")
    /** A carteira com passphrase que esta versao nao confere: recusa antes da passphrase e do PIN. */
    val semConferencia = json.optBoolean("semConferencia")
    val nomeDaCarteira: String = json.getString("nomeDaCarteira")
    /** L-2 (17/12/2026): sobe a cada travar no nucleo. */
    val epocaDoTravar: Int = json.optInt("epocaDoTravar", -1)
    private val e = json.getJSONObject("troca")

    /** `aceitaFora`: a troca aceita token fora da lista nesta rede (EVM e Solana). */
    class Rede(val id: String, val nome: String, val coingecko: String, val aceitaFora: Boolean = false,
               /** A troca tambem compra token fora da lista nesta rede (EVM); na Solana, so vende. */
               val compraFora: Boolean = false)

    private fun rede(j: JSONObject) = Rede(j.getString("id"), j.getString("nome"), j.getString("coingecko"), j.optBoolean("aceitaFora"), j.optBoolean("compraFora"))

    val alvo: String = e.getString("alvo")
    /** Qual troca do nucleo este retrato mostra: a tela que sai encerra so a dela. */
    val instancia: String = e.optString("instancia")
    val carteira: String? = e.opcional("carteira")
    /** L-2: a carteira do plano montado (a do resultado), que pode nao ser a escolhida agora. */
    val carteiraDoPlano: String? = e.opcional("carteiraDoPlano")
    /** M3 (17/12/2026): a carteira do plano nao esta aberta. O nucleo nao le o andamento; a tela fica parada no ultimo estado. */
    val longe: Boolean = e.optBoolean("longe")
    val observa: Boolean = e.getBoolean("observa")
    /** "agora" ou "limite". */
    val modo: String = e.getString("modo")
    val temLimite: Boolean = e.getBoolean("temLimite")
    val redes: List<Rede> = e.getJSONArray("redes").objetos().map(::rede)
    val rede: Rede? = e.optJSONObject("rede")?.let(::rede)
    val vende: AtivoDaTroca? = e.optJSONObject("vende")?.let(::AtivoDaTroca)
    val compra: AtivoDaTroca? = e.optJSONObject("compra")?.let(::AtivoDaTroca)
    val valor: String = e.getString("valor")
    /** Sobe quando o nucleo muda o texto do valor por conta propria: so entao o campo copia. */
    val versaoDoValor: Int = e.getInt("versaoDoValor")
    /** O valor a pagar, no inteiro da rede: o digitado ou o que a busca achou. */
    val entrada: String? = e.opcional("entrada")
    val recebeExato: Boolean = e.getBoolean("recebeExato")
    val recebido: String = e.getString("recebido")
    val versaoDoRecebido: Int = e.getInt("versaoDoRecebido")
    val resolvendo: Boolean = e.getBoolean("resolvendo")
    val abaixoDoAlvo: String? = e.opcional("abaixoDoAlvo")
    val saldo: String? = e.opcional("saldo")
    /** O que se vende, antes da primeira leitura das ordens desta carteira: a linha do saldo leva o indicador girando. */
    val lendoOrdens: Boolean = e.optBoolean("lendoOrdens")
    /** Pentest de 15/12/2026, M3: as ordens da rede da venda sem leitura ha 20 s ou mais: a nota acima do botao. */
    val notaDasOrdens: String? = e.opcional("notaDasOrdens")
    val saldoDaCompra: String? = e.opcional("saldoDaCompra")
    val temSaldo: Boolean = e.getBoolean("temSaldo")
    val passou: Boolean = e.getBoolean("passou")
    val tolerancia: Int = e.getInt("tolerancia")
    val automatica: Boolean = e.getBoolean("automatica")
    val toleranciaAuto: Int = e.getInt("toleranciaAuto")
    val chave: String = e.getString("chave")
    val podeCotar: Boolean = e.getBoolean("podeCotar")
    val cotando: Boolean = e.getBoolean("cotando")
    val emPartes: Boolean = e.getBoolean("emPartes")

    class Perna(val provedor: String, val fracao: Double, val recebe: String)
    class Alternativa(val provedor: String, val garante: String, val diferenca: String?, val usar: Boolean)
    class Partes(val deUmaVez: String, val emPartes: String, val ganho: String?, val notaDeUmaVez: String)
    class Cotacao(j: JSONObject) {
        val atual: Boolean = j.getBoolean("atual")
        val garantido: String = j.getString("garantido")
        /** O garantido proporcional ao valor novo, enquanto a cotacao e a do pedido anterior. */
        val estimativa: String? = j.opcional("estimativa")
        val preco: String = j.getString("preco")
        val precoInvertido: String = j.getString("precoInvertido")
        val rota: String = j.getString("rota")
        val provedores: List<String> = j.getJSONArray("provedores").textos()
        val taxaDaRede: Double? = j.duplo("taxaDaRede")
        val garantidoTexto: String = j.getString("garantidoTexto")
        val doProvedor: String = j.getString("doProvedor")
        val prazo: String? = j.opcional("prazo")
        val impacto: Double? = j.duplo("impacto")
        /** "normal", "visivel", "confirmar" ou "severo" (a partir de 15%: o aviso vermelho e o aceite, decisao do dono em 09/12/2026). */
        val nivel: String = j.getString("nivel")
        /** Na faixa vermelha do impacto: a porcentagem e a perda, na moeda do dono ou, sem preco, no token (`null` quando nao sai). */
        val impactoPercentual: String? = if (j.has("impactoPercentual") && !j.isNull("impactoPercentual")) j.getString("impactoPercentual") else null
        val impactoPerda: Double? = if (j.has("impactoPerda") && !j.isNull("impactoPerda")) j.getDouble("impactoPerda") else null
        val impactoPerdaNoToken: String? = if (j.has("impactoPerdaNoToken") && !j.isNull("impactoPerdaNoToken")) j.getString("impactoPerdaNoToken") else null
        val partes: Partes? = j.optJSONObject("partes")?.let {
            Partes(it.getString("deUmaVez"), it.getString("emPartes"), it.opcional("ganho"), it.getString("notaDeUmaVez"))
        }
        val tituloDaRota: String = j.getString("tituloDaRota")
        val pernas: List<Perna> = j.getJSONArray("pernas").objetos().map { Perna(it.getString("provedor"), it.getDouble("fracao"), it.getString("recebe")) }
        val explicacao: String = j.getString("explicacao")
        val alternativas: List<Alternativa> = j.getJSONArray("alternativas").objetos().map {
            Alternativa(it.getString("provedor"), it.getString("garante"), it.opcional("diferenca"), it.getBoolean("usar"))
        }
        /** So uma fonte de cotacao e sem preco de referencia: a tela avisa e pede o aceite. */
        val semComparacao: Boolean = j.getBoolean("semComparacao")
        /** Mais de 5% abaixo do preco de mercado: a porcentagem do aviso (`null` sem aviso); acima de 15%, em vermelho e com a perda. */
        val abaixoDoMercado: String? = if (j.has("abaixoDoMercado") && !j.isNull("abaixoDoMercado")) j.getString("abaixoDoMercado") else null
        val abaixoDoMercadoVermelho: Boolean = j.optBoolean("abaixoDoMercadoVermelho", false)
        val abaixoPerda: Double? = if (j.has("abaixoPerda") && !j.isNull("abaixoPerda")) j.getDouble("abaixoPerda") else null
        val abaixoPerdaNoToken: String? = if (j.has("abaixoPerdaNoToken") && !j.isNull("abaixoPerdaNoToken")) j.getString("abaixoPerdaNoToken") else null
        /** O desvio em bps: volta junto do aceite. */
        val desvio: String? = if (j.has("desvio") && !j.isNull("desvio")) j.getString("desvio") else null
        /** A perda que so a simulacao mostrou: a linha no lugar de "Taxa do token" (`null` quando a taxa veio da sonda). */
        val naSimulacao: String? = if (j.has("naSimulacao") && !j.isNull("naSimulacao")) j.getString("naSimulacao") else null
        /** O valor a pagar desta cotacao, na menor unidade: volta junto do aceite. */
        val entrada: String = j.getString("entrada")
        /** A rodada respondeu com parte dos provedores: a tela cota de novo em 2 s, e a completa vem do cache. */
        val parcial: Boolean = j.optBoolean("parcial", false)
        /** A taxa que o token cobra em cada transferencia, numa linha propria (`null` sem taxa); acima de 10%, o aceite. */
        val taxaDoToken: String? = if (j.has("taxaDoToken") && !j.isNull("taxaDoToken")) j.getString("taxaDoToken") else null
        val taxaPedeAceite: Boolean = j.optBoolean("taxaPedeAceite", false)
        val taxaBps: Int = j.optInt("taxaBps", 0)
        /** As frases dos poderes do dono do contrato do token comprado (`TokenRegistry.powerNotes`), no maximo duas. */
        val poderes: List<String> = j.optJSONArray("poderes")?.textos() ?: emptyList()
    }

    class Validade(val segundos: Double?, val titulo: String)
    class Livro(val id: String, val titulo: String)
    class ConferenciaDoPreco(val texto: String, val forte: Boolean, val confirmacao: String?, val confirmado: Boolean)
    class Limite(j: JSONObject) {
        val preco: String = j.getString("preco")
        val versaoDoPreco: Int = j.getInt("versaoDoPreco")
        val precoCompacto: String? = j.opcional("precoCompacto")
        val rotuloDoPreco: String = j.getString("rotuloDoPreco")
        /** A moeda em que o preco vem: a comprada na venda, a paga na compra. */
        val moedaDoPreco: String = j.optString("moedaDoPreco")
        /** Compra (pagando com stablecoin ou BNB): os degraus do preco descem ("-5%"). */
        val compra: Boolean = j.optBoolean("compra")
        val recebido: String = j.getString("recebido")
        /** O valor vendido saiu da conta (o recebido digitado com o preco fixo). */
        val calculado: Boolean = j.getBoolean("calculado")
        val validades: List<Validade> = j.getJSONArray("validades").objetos().map { Validade(it.duplo("segundos"), it.getString("titulo")) }
        val validade: Double? = j.duplo("validade")
        /** Onde a ordem fica (nas redes com a 1inch): os tres, o escolhido e a nota dele. */
        val livros: List<Livro> = j.optJSONArray("livros")?.objetos()?.map { Livro(it.getString("id"), it.getString("titulo")) } ?: emptyList()
        val livro: String? = j.opcional("livro")
        val notaDoLivro: String? = j.opcional("notaDoLivro")
        val alertaDoLivro: Boolean = j.optBoolean("alertaDoLivro")
        /** O livro que nao negocia o token deste par (a CoW, ou nenhum, com taxa na transferencia): o motivo. */
        val avisoDoLivro: String? = j.opcional("avisoDoLivro")
        /** O aviso acima em cautela (a ordem ainda sai pela 1inch), nao em falha; quem decide e o nucleo, nunca o texto. */
        val avisoDoLivroCautela: Boolean = j.optBoolean("avisoDoLivroCautela")
        val semPrazo: String? = j.opcional("semPrazo")
        val custodia: String? = j.opcional("custodia")
        val conferencia: ConferenciaDoPreco? = j.optJSONObject("conferencia")?.let {
            ConferenciaDoPreco(it.getString("texto"), it.getBoolean("forte"), it.opcional("confirmacao"), it.getBoolean("confirmado"))
        }
        val editando: String? = j.opcional("editando")
        /** Refazer quando vencer: so na CoW e com prazo. */
        val podeRefazer: Boolean = j.optBoolean("podeRefazer")
        val refazer: Boolean = j.optBoolean("refazer")
    }

    val cotacao: Cotacao? = e.optJSONObject("cotacao")?.let(::Cotacao)
    val limite: Limite? = e.optJSONObject("limite")?.let(::Limite)
    val erro: String? = e.opcional("erro")
    val erroDoPlano: String? = e.opcional("erroDoPlano")
    /** c-221: o aviso do "Max" que desceu o valor da ordem limite, em cautela, abaixo do "Você recebe". */
    val avisoDoMax: String? = e.opcional("avisoDoMax")
    /** c-218: a troca ou o envio anterior desta conta sem resposta da rede, em cautela; nao bloqueia nada. */
    val avisoSemResposta: String? = e.opcional("avisoSemResposta")
    val naoVerificado: String? = e.opcional("naoVerificado")
    val impactoAceito: Boolean = e.getBoolean("impactoAceito")
    val taxaDoTokenAceita: Boolean = e.optBoolean("taxaDoTokenAceita", false)
    val semComparacaoAceita: Boolean = e.getBoolean("semComparacaoAceita")
    val semComparacaoCaiu: Boolean = e.getBoolean("semComparacaoCaiu")
    val abaixoDoMercadoAceito: Boolean = e.optBoolean("abaixoDoMercadoAceito", false)
    val abaixoDoMercadoCaiu: Boolean = e.optBoolean("abaixoDoMercadoCaiu", false)
    val botao: String = e.getString("botao")
    val botaoLigado: Boolean = e.getBoolean("botaoLigado")
    val protecao: Boolean = e.getBoolean("protecao")
    val etapa: String = e.getString("etapa")

    /** Os textos de cada etapa, pelo que a revisao assina: troca, ordem limite ou cancelamento. */
    class Frases(j: JSONObject) {
        val tipo: String = j.getString("tipo")
        val montando: String = j.getString("montando")
        val naoMontou: String = j.getString("naoMontou")
        val confirmar: String = j.getString("confirmar")
        val enviando: String = j.getString("enviando")
        val feito: String = j.getString("feito")
        val mensagemDoFeito: String = j.getString("mensagemDoFeito")
        val incerto: String = j.getString("incerto")
        val passo: String? = j.opcional("passo")
    }

    class Revisao(j: JSONObject) {
        val titulo: String = j.getString("titulo")
        val sai: String? = j.opcional("sai")
        val entra: String? = j.opcional("entra")
        val enderecos: List<Pair<String, String>> = j.getJSONArray("enderecos").objetos().map { it.getString("rotulo") to it.getString("valor") }
        val linhas: List<Pair<String, String>> = j.getJSONArray("linhas").objetos().map { it.getString("rotulo") to it.getString("valor") }
        val avisos: List<String> = j.getJSONArray("avisos").textos()
        val transacoes: Int = j.getInt("transacoes")
        /** c-219: o cartao das varias transacoes, do nucleo (`TradeTransactionsNote`). */
        val tituloDasTransacoes: String = j.optString("tituloDasTransacoes")
        val mensagemDasTransacoes: String? = j.opcional("mensagemDasTransacoes")
        val nota: String = j.getString("nota")
        val erro: String? = j.opcional("erro")
        /** A troca e a ordem limite numa conta que nao recebe: o motivo, e o confirmar apagado (15/11/2026). */
        val fechada: String? = j.opcional("fechada")
        /** A ordem nas duas: o texto da caixa de aceite, se ela foi marcada e o plano a que a marca vale (como no iOS). */
        val aceite: String? = j.opcional("aceite")
        val aceitou: Boolean = j.optBoolean("aceitou", false)
        val plano: String = j.optString("plano", "")
        /** O conteudo da revisao: muda so quando o que a tela mostra muda (o plano renovado com outra revisao, item 5, como no iOS). */
        val epoca: String = j.optString("epoca", "")
        /** A ordem aberta igual a esta, criada ha poucos minutos (17/12/2026): ha quantos minutos. nil: nenhuma. 0: ha uma igual sem
         *  a hora de criacao (o XRP Ledger, a Stellar, a 1inch sem data; c-206, M1). */
        val igualAbertaHaMinutos: Int? = if (j.has("igualAbertaHaMinutos")) j.optInt("igualAbertaHaMinutos") else null
        /** L4 (revisao de 17/12/2026): a lista das ordens desta rede nao respondeu a tempo, e a igual nao foi conferida. */
        val igualNaoConferida: Boolean = j.optBoolean("igualNaoConferida")
        /** O botao "Remover contrato desta conta" no aviso de delegacao (08/12/2026): a carteira e a rede, ou nada. */
        val removerContrato: JSONObject? = j.optJSONObject("removerContrato")
        /** A revisao repete o aviso de abaixo do preco de mercado do formulario (revisao final de 08/12/2026, como no iOS). */
        val abaixoDoMercado: AbaixoDoMercado? = j.optJSONObject("abaixoDoMercado")?.let { AbaixoDoMercado(it) }
        /** O impacto no preco a partir de 15%: a revisao repete o aviso vermelho do formulario (09/12/2026, como no iOS). */
        val impactoSevero: ImpactoSevero? = j.optJSONObject("impactoSevero")?.let { ImpactoSevero(it) }
    }

    /** A porcentagem do impacto e a perda: na moeda do dono ou, sem preco, no token; as duas nulas quando a perda nao sai. */
    class ImpactoSevero(j: JSONObject) {
        val percentual: String = j.getString("percentual")
        val perda: Double? = if (j.has("perda") && !j.isNull("perda")) j.getDouble("perda") else null
        val perdaNoToken: String? = if (j.has("perdaNoToken") && !j.isNull("perdaNoToken")) j.getString("perdaNoToken") else null
    }

    /** A porcentagem, a faixa vermelha (acima de 15%) e, nela, a perda: na moeda do dono ou, sem preco, no token. */
    class AbaixoDoMercado(j: JSONObject) {
        val percentual: String = j.getString("percentual")
        val vermelho: Boolean = j.optBoolean("vermelho", false)
        val perda: Double? = if (j.has("perda") && !j.isNull("perda")) j.getDouble("perda") else null
        val perdaNoToken: String? = if (j.has("perdaNoToken") && !j.isNull("perdaNoToken")) j.getString("perdaNoToken") else null
    }

    class Resultado(val id: String?, val explorador: String, val url: String?, val situacao: String, val detalhe: String?, val ordem: Boolean,
                    val parcial: Boolean = false, val primeiraLeituraMs: Long = 2_000, val leituraMs: Long = 4_000)
    class Andamento(val estado: String, val fracao: Double, val recebido: String, val garantido: String)

    val frases: Frases? = e.optJSONObject("frases")?.let(::Frases)
    val revisaoVende: AtivoDaTroca? = e.optJSONObject("revisaoVende")?.let(::AtivoDaTroca)
    val revisaoCompra: AtivoDaTroca? = e.optJSONObject("revisaoCompra")?.let(::AtivoDaTroca)
    val falhaDaMontagem: String? = e.opcional("falhaDaMontagem")
    /** Edicao: a etapa 1 (cancelar a ordem atual) ja saiu. */
    val cancelou: Boolean = e.getBoolean("cancelou")
    val revisao: Revisao? = e.optJSONObject("revisao")?.let(::Revisao)
    val resultado: Resultado? = e.optJSONObject("resultado")?.let {
        Resultado(it.opcional("id"), it.getString("explorador"), it.opcional("url"), it.getString("situacao"), it.opcional("detalhe"), it.getBoolean("ordem"),
                  it.optBoolean("parcial"), it.optLong("primeiraLeituraMs", 2_000), it.optLong("leituraMs", 4_000))
    }
    val andamento: Andamento? = e.optJSONObject("andamento")?.let {
        Andamento(it.getString("estado"), it.getDouble("fracao"), it.getString("recebido"), it.getString("garantido"))
    }
    val semAndamento: Boolean = e.getBoolean("semAndamento")
    val detalheIncerto: String? = e.opcional("detalheIncerto")
    /** I2 da auditoria 9: o incerto cujo "Enviar de novo" nunca mais sai nesta revisao; a tela tira o botao. */
    val semReenvio: Boolean = e.optBoolean("semReenvio", false)
    /** A CoW recusou com certeza: o motivo exato (etapa "recusada"). */
    val motivoDaRecusa: String? = e.opcional("motivoDaRecusa")
    /** C2: a recusa e o aviso de preco abaixo do mercado na etapa 2 da edicao: a tela mostra o "Criar mesmo assim". */
    val criarMesmoAssim: Boolean = e.optBoolean("criarMesmoAssim", false)
    /** O que ja tinha entrado na rede antes da recusa, e a ordem assinada para cancelar na cadeia. */
    val notasDaRecusa: List<String> = e.optJSONArray("notasDaRecusa")?.textos() ?: emptyList()
    /** A ordem dupla que ficou so na CoW: o que houve com a da 1inch, na tela de enviada (como no iOS). */
    val notaDaEnviada: String? = e.opcional("notaDaEnviada")
    /** Esperando o cancelamento da ordem antiga ficar definitivo na rede (minutos): a tela nao apaga sozinha nessa espera. */
    val esperaLonga: Boolean = e.optBoolean("esperaLonga")
    /** Editando e so o "Refazer quando vencer" mudou: o botao ("Salvar") grava pelo "troca.salvarRefazer", sem revisao (como no iOS). */
    val soRefazer: Boolean = e.optBoolean("soRefazer")
    /** Depois de gravar o "Refazer quando vencer": o aviso curto, e a tela de editar fecha. */
    val salvo: String? = e.opcional("salvo")
    /** Editando a da 1inch ou as gemeas: so o "Refazer quando vencer" se grava. A nota da tela (no lugar da de sempre), e o
     *  botao fica no "Salvar", apagado ate o interruptor mudar (como no iOS). Nula nas outras. */
    val notaSoRefazer: String? = e.opcional("notaSoRefazer")

    /** O passo do envio da ordem limite (como no iOS): o titulo e a contagem ("1 de 2"; nula com um passo so). */
    /** `cancelavel`: o "Cancelar" aparece (o passo e de antes de a ordem ir a um livro, e o nucleo ainda nao aceitou o pedido). */
    /** `livro`: o passo e o pedido a um livro (com prazo, sem espera de bloco); `umInch`: o da 1inch na ordem nas duas. */
    class Progresso(val titulo: String, val contagem: String?, val cancelavel: Boolean, val livro: Boolean, val umInch: Boolean)
    val progresso: Progresso? = e.optJSONObject("progresso")?.let {
        Progresso(it.getString("titulo"), it.opcional("contagem"), it.optBoolean("cancelavel"), it.optBoolean("livro"), it.optBoolean("umInch"))
    }
    val ordemRecusada: String? = e.opcional("ordemRecusada")
    /** O titulo da recusa quando nao e a da CoW (a ordem so da 1inch); nulo, o de sempre. */
    val tituloDaRecusa: String? = e.opcional("tituloDaRecusa")
    val valorEmMoeda: Double? = e.duplo("valorEmMoeda")
}

/** Uma linha da escolha de token. */
class OpcaoDeToken(j: JSONObject) {
    val ativo = AtivoDaTroca(j.getJSONObject("ativo"))
    val quantidade: String? = j.opcional("quantidade")
    val fora: Boolean = j.getBoolean("fora")
    /** Uma moeda que a carteira tem em outra rede: escolher leva a troca para la. */
    val outraRede: Boolean = j.optBoolean("outraRede")
    /** O token fora da lista: a logo da moeda que o nucleo confirma pelo contrato (`TokenLogoPolicy`, 14/12/2026). Null: as letras. */
    val logoConfirmada: String? = j.opcional("logoConfirmada")
}

/**
 * A troca de uma tela. O estado fica no nucleo: a da aba (`ControleDaTroca.aba`) vive enquanto o
 * app esta aberto, e a aba que sai e volta pega o mesmo retrato; editar e cancelar uma ordem tem a
 * propria, que sai da memoria quando a tela fecha. O que chegar fora de ordem e descartado.
 */
class ControleDaTroca(val alvo: String) {
    var retrato by mutableStateOf<RetratoDaTroca?>(null)
        private set
    var trabalhando by mutableStateOf(false)
    /** Segundos ate a proxima cotacao. */
    var proxima by mutableIntStateOf(15)
    /** Uma rodada de cotacao no ar. */
    var buscando by mutableStateOf(false)
    /** Na aba: a Ponte escolhida no seletor (ela tem o proprio formulario, fora da troca). */
    var naPonte by mutableStateOf(false)

    /**
     * `instancia`: a troca do nucleo de quando a chamada comecou. A resposta que chega depois (a tela que pediu ja saiu) so vale
     * para ela: de outra troca no mesmo alvo (a tela seguinte de uma fila), fica de fora (17/12/2026).
     */
    fun aplicar(json: JSONObject, instancia: String? = null) {
        val novo = runCatching { RetratoDaTroca(json) }.getOrNull() ?: return
        if (novo.alvo != alvo) return
        if (!instancia.isNullOrEmpty() && novo.instancia.isNotEmpty() && novo.instancia != instancia) return
        val atual = retrato
        if (atual != null && novo.numero <= atual.numero) return
        retrato = novo
        // Outra troca pedida por esta tela (uma segunda criacao): a falta da de antes nao vale para ela.
        if (perdida && novo.instancia != atual?.instancia) perdida = false
    }

    /**
     * Quem e este controle (achado 2 da auditoria de 0fa31e71): vai como "tela" nos pedidos que criam a troca, o nucleo guarda na
     * troca e devolve no retrato. Unico no processo (o nucleo vive no mesmo processo, e as trocas dele com ele).
     */
    private val codigo = proximoCodigo.incrementAndGet()

    /**
     * Sem retrato ainda: so o da troca que este controle pediu (o codigo dele no retrato). A retomada e a gemea montam no nucleo
     * antes de responder, e o "Conferindo na rede..." chega so por evento; o evento de outra troca do mesmo alvo (de outra tela, ou
     * de uma tela anterior que ainda envia) nunca entra, e a resposta da chamada que cria nunca fica de fora pelo numero dele.
     */
    private fun aplicarDaTela(json: JSONObject) {
        if (json.optJSONObject("troca")?.optInt("tela", 0) != codigo) return
        aplicar(json)
    }

    /**
     * A troca do nucleo ja nao existe para esta tela (o nucleo respondeu "troca.semTela" a uma chamada com a instancia dela: o
     * apagar tudo, ou tirada do lugar ha muito tempo). A tela para de ler e deixa fechar, sem tocar em outra troca.
     */
    var perdida by mutableStateOf(false)
        private set

    /**
     * O retrato que chega por evento (`OuvirEventos`), so da troca do nucleo desta tela. Os eventos sao de todas as trocas, e o
     * filtro do alvo nao basta: a retomada de uma ordem que ainda envia com a tela fechada (o teto do passo do livro deixa fechar)
     * continua mandando retratos com o mesmo alvo depois que a retomada de outra ordem pos a troca dela no lugar. A tela nova
     * mostrava o andamento e o fim da outra, o "Fechar" da "Ordem enviada" alheia mandava o "troca.fechar" para a troca desta
     * tela (a revisao dela sumia calada), e o "formulario" da outra fechava esta tela sozinho (auditoria de 6711aa6f).
     * Com retrato, so a troca dele. Sem retrato ainda (a primeira chamada no ar), so a troca que esta tela pediu, pelo codigo dela
     * (`aplicarDaTela`): antes era a troca que nenhuma outra tela tinha mostrado, e o primeiro evento perdido (o fluxo guarda 64)
     * ou duas telas do mesmo alvo sem retrato deixavam a tela adotar a troca de outra (achado 2 da auditoria de 0fa31e71).
     * A da aba e uma so no nucleo (`Troca.aba`): segue como antes.
     */
    fun aplicarEvento(json: JSONObject) {
        if (alvo == "aba") {
            aplicar(json)
            return
        }
        val minha = retrato?.instancia.orEmpty()
        if (minha.isNotEmpty()) aplicar(json, minha) else aplicarDaTela(json)
    }

    /** As chamadas rapidas em fila, na ordem da digitacao: uma letra antiga nunca chega depois. */
    private val fila = Mutex()

    /** As que vao a rede: fora da fila, para nao segurar a digitacao. */
    private val longas = setOf("troca.cotar", "troca.revisar", "troca.remontar", "troca.cancelar", "troca.retransmitir", "troca.acompanhar", "troca.lerSaldo")

    /**
     * A chamada e a aplicacao da resposta nao sao canceladas com a tela que pediu (17/12/2026, Play 1016): a tela que sai da
     * composicao no meio (o "Tentar de novo" ou o "Enviar de novo" trocam de ramo no primeiro evento) cancelava o pedido, e a
     * resposta do nucleo, que chega de qualquer jeito, caia. Aplicada sempre, pelo numero (o retrato mais velho fica de fora).
     *
     * Achado 1 da auditoria de 0fa31e71: fora da aba, a tela que ja mostra uma troca manda a instancia dela, o nucleo responde so
     * com ela (mesmo tirada do lugar por outra tela do mesmo alvo) e a resposta so vale para ela. Antes a chamada ia a troca que
     * estivesse no lugar do alvo: a revisao de baixo pegava o retrato da de cima, ficava presa a ela e fechava com ela. Os pedidos
     * que criam a troca (`criam`) levam o codigo desta tela, e a troca que voltam passa a ser a desta tela (a segunda criacao no
     * mesmo controle troca de troca).
     */
    suspend fun chamar(metodo: String, corpo: JSONObject = JSONObject()): Boolean {
        corpo.put("alvo", alvo)
        val cria = alvo != "aba" && metodo in criam
        val minha = if (alvo == "aba" || cria) "" else retrato?.instancia.orEmpty()
        if (cria) corpo.put("tela", codigo)
        if (minha.isNotEmpty()) corpo.put("instancia", minha)
        if (cria) criando.incrementAndGet()
        return try {
            // A revisao so parte depois das mudancas do formulario que ainda estao na fila: congela o pedido que a tela mostra.
            if (metodo == "troca.revisar") fila.withLock { }
            withContext(NonCancellable) {
                val resposta = if (metodo in longas) Api.objeto(metodo, corpo) else fila.withLock { Api.objeto(metodo, corpo) }
                when {
                    alvo == "aba" -> aplicar(resposta)
                    minha.isNotEmpty() -> aplicar(resposta, minha)
                    // A que cria, e a chamada sem retrato ainda: so a troca que esta tela pediu.
                    else -> aplicarDaTela(resposta)
                }
            }
            true
        } catch (erro: FalhaDoNucleo) {
            if (erro.codigo == "troca.semTela" && minha.isNotEmpty()) perdida = true
            false
        } finally {
            // Achado A da auditoria de 9f730c9b: a tela saiu com esta chamada que cria no ar. Uma vez por chamada que cria, nunca de
            // dentro do `encerrar` (sem laco), e nunca na tela fechada com o envio no ar (`mantida`: o vigia do fim encerra).
            if (cria && criando.decrementAndGet() == 0 && saiu && !mantida) pedirEncerrar()
        }
    }

    /** Uma mudanca do formulario ("troca.definir"), na fila da digitacao. */
    fun definir(mudanca: JSONObject) {
        escopo.launch { chamar("troca.definir", mudanca) }
    }

    /** As revisoes desta troca na tela agora: o vigia do fim (`fecharAoTerminar`) so reabre a tela com nenhuma. */
    var telasNaFrente = 0
    /** Fechada no "sem resposta": a troca fica no nucleo (o `encerrar` da tela que saiu nao a tira) ate o fim voltar a tela. */
    private var mantida = false

    /**
     * A revisao fechada sem resposta, passado o teto do envio (17/12/2026): o nucleo fica em "enviando" ate o envio acabar. Le de
     * 5 em 5 s, por ate 10 minutos, so a troca desta tela (outra no mesmo alvo, a tela seguinte de uma fila, fica de fora). Quando
     * o envio acaba, a tela volta na aba Trocar com o fim, e o dono fecha: o incerto guarda o "Enviar de novo" dos mesmos bytes, a
     * recusa diz o motivo, e a etapa 2 de uma edicao continua dali. Antes o vigia fechava a troca no incerto (o reenvio sumia) e
     * na recusa (o motivo nunca aparecia) (revisao de 17/12/2026, L5).
     */
    fun fecharAoTerminar() {
        val minha = retrato?.instancia.orEmpty()
        // L-2 (17/12/2026): a carteira do plano e o travar de quando a tela fechou. A revisao so volta sozinha com o app destravado,
        // sem nenhum travar desde agora e com a mesma carteira escolhida; senao o resultado fica na lista de ordens (e no cartao
        // das trocas), e nada aparece por cima da carteira errada nem logo depois do PIN.
        val carteiraDoPlano = retrato?.carteiraDoPlano
        val epocaNoComeco = retrato?.epocaDoTravar ?: -1
        mantida = true
        escopo.launch {
            try {
                repeat(120) {
                    delay(5_000)
                    val resposta = try {
                        Api.objeto("troca.estado", pedidoDoEstado(minha))
                    } catch (erro: FalhaDoNucleo) {
                        // A troca desta tela nao existe mais no nucleo: nada a esperar, e nada de outra troca e tocado.
                        if (erro.codigo == "troca.semTela" && minha.isNotEmpty()) {
                            mantida = false
                            return@launch
                        }
                        return@repeat
                    }
                    val novo = runCatching { RetratoDaTroca(resposta) }.getOrNull() ?: return@repeat
                    // Outra troca tomou o alvo (a tela seguinte de uma fila): esta nao e mais lida daqui, e nada da outra e tocado.
                    if (minha.isNotEmpty() && novo.instancia.isNotEmpty() && novo.instancia != minha) {
                        mantida = false
                        return@launch
                    }
                    aplicar(resposta, minha)
                    when (retrato?.etapa) {
                        "enviando", "esperandoCancelamento" -> return@repeat
                        "formulario" -> {
                            mantida = false
                            return@launch
                        }
                    }
                    val podeReabrir = App.estado.fase == "unlocked" && epocaNoComeco >= 0 && retrato?.epocaDoTravar == epocaNoComeco &&
                        carteiraDoPlano != null && App.estado.selecionada == carteiraDoPlano
                    if (podeReabrir) {
                        mantida = false
                        if (telasNaFrente == 0) reabrir()
                        return@launch
                    }
                    // L7 da auditoria de 17/12/2026: sem reabrir agora. Enviada ou recusada: a troca sai do nucleo (o resultado fica na
                    // lista de ordens; a edicao parada depois do cancelamento fica suspensa e volta pela lista). Incerta: fica, com os
                    // bytes do "Enviar de novo", e a revisao volta assim que o app estiver destravado com a carteira do plano
                    // escolhida. Antes ela ficava no nucleo sem tela nenhuma, e a troca critica prendia o toque nas notificacoes.
                    // L5 (17/12/2026): a cada volta, o que o nucleo tem agora. A espera para (e a troca sai) quando outra troca tomou o
                    // alvo, quando ela saiu do incerto, depois de apagar tudo, ou quando a carteira do plano foi removida; antes ela
                    // girava para sempre neste escopo do processo e reabria com o retrato velho.
                    if (retrato?.etapa == "incerta" && carteiraDoPlano != null) {
                        while (true) {
                            delay(2_000)
                            val estado = App.estado
                            val agora = if (estado.fase == "onboarding") null else try {
                                Api.objeto("troca.estado", pedidoDoEstado(minha))
                            } catch (erro: FalhaDoNucleo) {
                                if (erro.codigo == "troca.semTela" && minha.isNotEmpty()) {
                                    mantida = false
                                    if (telasNaFrente == 0) encerrar()
                                    return@launch
                                }
                                continue
                            }
                            val lido = agora?.let { runCatching { RetratoDaTroca(it) }.getOrNull() }
                            if (agora != null && lido == null) continue
                            val acabou = lido == null || (minha.isNotEmpty() && lido.instancia != minha) || lido.etapa != "incerta" ||
                                (estado.fase == "unlocked" && estado.carteiras.none { it.id == carteiraDoPlano })
                            if (acabou) {
                                mantida = false
                                if (telasNaFrente == 0) encerrar()
                                return@launch
                            }
                            if (estado.fase == "unlocked" && estado.selecionada == carteiraDoPlano) {
                                if (agora != null) aplicar(agora, minha)
                                mantida = false
                                if (telasNaFrente == 0) reabrir()
                                return@launch
                            }
                        }
                    }
                    mantida = false
                    if (telasNaFrente == 0) encerrar()
                    return@launch
                }
                // L-2: dez minutos ainda enviando: a espera para aqui, e a troca nao fica presa na memoria do nucleo para sempre (a
                // de editar no meio fica suspensa no nucleo e volta pela lista; o resultado aparece na lista de ordens).
                mantida = false
                if (telasNaFrente == 0) encerrar()
            } finally {
                ControleDasOrdens.reler()
            }
        }
    }

    /** O "troca.estado" da espera do fim: so a troca desta tela, mesmo tirada do lugar por outra tela do mesmo alvo (achado 1). */
    private fun pedidoDoEstado(minha: String) = JSONObject().put("alvo", alvo).apply {
        if (alvo != "aba" && minha.isNotEmpty()) put("instancia", minha)
    }

    /** As leituras fora do `chamar` (a lista de moedas, as sugeridas, a conferencia na rede): tambem so da troca desta tela. */
    private fun pedidoDaTela() = pedidoDoEstado(retrato?.instancia.orEmpty())

    /** A revisao desta troca de novo, na aba Trocar, com o que o nucleo tem agora (o fim do envio, ou a etapa 2 da edicao). */
    private fun reabrir() {
        val controle = this
        // A revisao volta: a saida de antes nao vale mais, e a nova tela pede o `encerrar` quando sair.
        saiu = false
        app.escalibur.wallet.ui.principal.Navegacao.aba = app.escalibur.wallet.ui.principal.Aba.trocar
        app.escalibur.wallet.ui.principal.Navegacao.cobrir {
            RevisaoDaTroca(controle, encerra = controle.alvo != "aba") { it.chamar("troca.estado") }
        }
    }

    /** Uma chamada longa, com o botao carregando. */
    suspend fun trabalhar(metodo: String, corpo: JSONObject = JSONObject()): Boolean {
        trabalhando = true
        try {
            return chamar(metodo, corpo)
        } finally {
            trabalhando = false
        }
    }

    /**
     * A tela desta troca saiu (achado A da auditoria de 9f730c9b): a chamada que cria e volta depois disso pede o `encerrar` de
     * novo, ja com a troca que trouxe. Antes, a tela que saia antes do primeiro retrato (o travar ou o toque numa notificacao no
     * meio da primeira chamada) mandava o `encerrar` sem instancia, o nucleo nao tirava nada, e a troca ficava sem tela contando
     * como critica. Volta a falso quando a revisao desta troca reabre (`reabrir`).
     */
    @Volatile private var saiu = false
    /** As chamadas que criam a troca no ar: com alguma, o `encerrar` sem retrato espera ela voltar (nunca tira a troca no meio dela). */
    private val criando = AtomicInteger(0)

    /** A tela de editar ou de cancelar fechou: a troca dela sai da memoria do nucleo. */
    fun encerrar() {
        if (alvo == "aba") return
        saiu = true
        if (mantida) return
        pedirEncerrar()
    }

    /**
     * Com a troca que esta tela tinha: o nucleo so tira da memoria essa. Numa fila, a tela seguinte ja pos a dela no mesmo alvo, e
     * este pedido chegando depois apagava a da seguinte (pentest final de 07/12/2026). Sem retrato: o codigo desta tela, so com a
     * chamada que cria ja de volta (ela pede de novo ao voltar, em `chamar`); o nucleo tira as trocas do alvo com esse codigo.
     */
    private fun pedirEncerrar() {
        val instancia = retrato?.instancia.orEmpty()
        if (instancia.isEmpty() && criando.get() > 0) return
        CoroutineScope(Dispatchers.IO).launch {
            val corpo = JSONObject().put("alvo", alvo)
            if (instancia.isNotEmpty()) corpo.put("instancia", instancia) else corpo.put("tela", codigo)
            withContext(NonCancellable) { runCatching { Api.objeto("troca.encerrar", corpo) } }
        }
    }

    suspend fun opcoes(vende: Boolean): List<OpcaoDeToken> =
        runCatching { Api.lista("troca.opcoes", pedidoDaTela().put("vende", vende)).objetos().map(::OpcaoDeToken) }.getOrDefault(emptyList())

    /**
     * As moedas de outras redes (`ativos`, como a folha mostra para o texto) achadas na rede da venda pela lista de dentro do
     * app, sem rede nenhuma (revisao de privacidade de 10/12/2026, o `TradeCatalog.nearby` do nucleo).
     */
    suspend fun sugeridasNaRede(texto: String, ativos: List<String>): List<JSONObject> = runCatching {
        Api.lista("troca.sugeridasNaRede", pedidoDaTela().put("texto", texto).put("ativos", JSONArray(ativos))).objetos()
    }.getOrDefault(emptyList())

    /**
     * O toque na sugerida: a conferencia nas duas fontes ("ok", "recusada" ou "indisponivel"); nil se o nucleo nao respondeu.
     * Vai so o id da moeda: o nucleo refaz os candidatos pela lista de dentro e escolhe o contrato so entre eles.
     */
    suspend fun conferirNaRede(moeda: String): JSONObject? = runCatching {
        Api.objeto("troca.conferirNaRede", pedidoDaTela().put("moeda", moeda))
    }.getOrNull()

    companion object {
        /** As mudancas do formulario vivem alem da tela: a que saiu ainda chega ao nucleo. */
        private val escopo = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

        private val proximoCodigo = AtomicInteger(0)

        /**
         * Os pedidos que criam (ou retomam) a troca de uma tela, antes do ramo comum do nucleo (`Troca.chamar`): levam o codigo da
         * tela e nao a instancia, e a troca que voltam passa a ser a da tela.
         */
        private val criam = setOf("troca.editar", "troca.renovar", "troca.refazer", "troca.criarDeNovo", "troca.retomar", "troca.gemea",
                                  "troca.cancelar")

        val aba = ControleDaTroca("aba")

        /**
         * "Trocar", "Vender" e "Comprar" de outra tela: a aba abre na rede do ativo, com ele de um
         * lado. Devolve se o nucleo aceitou (ativo que pode ir para a troca, sem revisao aberta).
         */
        suspend fun preparar(ativo: String, vende: Boolean): Boolean {
            if (!aba.chamar("troca.preparar", JSONObject().put("ativo", ativo).put("vende", vende))) return false
            // O nucleo ja pos a troca imediata, mas a Ponte e escolha so desta tela: deixada na Ponte, a aba abria nela e nao na
            // troca com a moeda. Comprar e Vender da pagina da moeda abrem sempre a troca imediata (pedido do dono, 15/12/2026).
            aba.naPonte = false
            return true
        }

        /** Todos os ativos podem ir para a troca. */
        suspend fun permite(ativos: List<String>): Boolean =
            runCatching { Api.objeto("troca.permite", JSONObject().put("ativos", JSONArray(ativos))).getBoolean("permite") }.getOrDefault(false)
    }
}

// MARK: As ordens abertas

class LinhaDaOrdem(j: JSONObject) {
    val id: String = j.getString("id")
    val rede: String = j.getString("rede")
    val redeNome: String = j.getString("redeNome")
    val redeCoingecko: String = j.getString("redeCoingecko")
    val vende: AtivoDaTroca? = j.optJSONObject("vende")?.let(::AtivoDaTroca)
    /** O ativo comprado: a segunda logo da linha (16/12/2026, a mesma linha do "Renovar todas"). */
    val compra: AtivoDaTroca? = j.optJSONObject("compra")?.let(::AtivoDaTroca)
    val titulo: String = j.getString("titulo")
    val tituloCurto: String = j.getString("tituloCurto")
    val detalhe: String = j.getString("detalhe")
    val porNoMinimo: String = j.getString("porNoMinimo")
    val preco: String? = j.opcional("preco")
    val precoCurto: String? = j.opcional("precoCurto")
    /** Quando vence, em milissegundos; nil e ate cancelar. */
    val vence: Long? = j.duplo("vence")?.toLong()
    val fracao: Double? = j.duplo("fracao")
    val recebido: String? = j.opcional("recebido")
    val falta: String? = j.opcional("falta")
    val criada: Long? = j.duplo("criada")?.toLong()
    /** "Onde": o livro de cada ordem da linha ("CoW Protocol · 1inch" nas gemeas); o sem saldo agora, em cautela (como no iOS). */
    val onde: List<LivroDaOrdem> = j.getJSONArray("onde").objetos().map(::LivroDaOrdem)
    val podeCancelar: Boolean = j.getBoolean("podeCancelar")
    /** Editar precisa dos dois ativos conhecidos e de uma ordem que a CoW lista. */
    val podeEditar: Boolean = j.optBoolean("podeEditar")
    val explicacao: String = j.getString("explicacao")
    /** "Refazer quando vencer" ligado nesta ordem; nulo sem prazo ou na rede sem refazer. */
    val refazer: Boolean? = if (j.has("refazer") && !j.isNull("refazer")) j.getBoolean("refazer") else null
    /** A ordem assinada que so este aparelho conhece (a CoW disse que recusou, ou nao respondeu): avisa e so cancela na cadeia. */
    val semConfirmacao: Boolean = j.optBoolean("semConfirmacao")
    /** A etiqueta e a frase da guardada: recusada de vez pela CoW, ou sem confirmacao. */
    val etiquetaDaGuardada: String? = j.opcional("etiquetaDaGuardada")
    val notaDaGuardada: String? = j.opcional("notaDaGuardada")
    /** A ordem dupla: com quem divide a venda, ou que a irma executou primeiro. */
    val notaDoLivro: String? = j.opcional("notaDoLivro")
    val perdeuParaIrma: Boolean = j.optBoolean("perdeuParaIrma")
    /** A da CoW vencida pela irma da 1inch: sem editar, e cancelar como a acao principal (como no iOS). */
    val cancelarAgora: Boolean = j.optBoolean("cancelarAgora")
    /** As gemeas de uma ordem nas duas numa linha so (02/12/2026): o id da da 1inch; a linha e a da CoW. */
    val gemea: String? = j.opcional("gemea")
    /** A da 1inch e as gemeas com o Editar so do "Refazer quando vencer": a nota da folha (como no iOS). Nula nas outras. */
    val notaDoEditar: String? = j.opcional("notaDoEditar")
    /** As gemeas: o risco de vender o dobro, na folha, abaixo do quadro (como no iOS). Nula nas outras. */
    val notaDoPar: String? = j.opcional("notaDoPar")
    /** Pentest de 15/12/2026, N1: a ordem numa troca em curso (edicao, renovacao ou o lote): a folha diz por que nao ha acoes. */
    val notaDaTroca: String? = j.opcional("notaDaTroca")
    /** "Criar também na 1inch" / "Criar também na CoW" (14/12/2026): o texto do botao da folha; nulo sem botao. */
    val criarGemea: String? = j.opcional("criarGemea")
    /** A ordem so da 1inch: a folha pergunta ao nucleo ("ordens.gemea") se a CoW negocia o par, e o botao vem na resposta. */
    val consultarGemea: Boolean = j.optBoolean("consultarGemea")
}

class LivroDaOrdem(j: JSONObject) {
    val nome: String = j.getString("nome")
    val semSaldo: Boolean = j.optBoolean("semSaldo")
}

/** Uma linha do "Renovar todas": a ordem renovada e, nas gemeas, a da 1inch, cancelada antes numa revisao propria. */
class Renovavel(j: JSONObject) {
    val ordem: String = j.getString("ordem")
    val cancelarAntes: String? = j.opcional("cancelarAntes")
}

class OrdemTerminada(j: JSONObject) {
    val id: String = j.getString("id")
    val vende: AtivoDaTroca? = j.optJSONObject("vende")?.let(::AtivoDaTroca)
    val titulo: String = j.getString("titulo")
    val resultado: String = j.getString("resultado")
    val executada: Boolean = j.getBoolean("executada")
    val fracao: Double = j.getDouble("fracao")
}

class RetratoDasOrdens(j: JSONObject) {
    val carregando: Boolean = j.getBoolean("carregando")
    val falha: String? = j.opcional("falha")
    val ordens: List<LinhaDaOrdem> = j.getJSONArray("ordens").objetos().map(::LinhaDaOrdem)
    val terminadas: List<OrdemTerminada> = j.getJSONArray("terminadas").objetos().map(::OrdemTerminada)
    val semResposta: String? = j.opcional("semResposta")
    val podeAssinar: Boolean = j.getBoolean("podeAssinar")
    /** "Renovar todas": as ordens que ele refaz, e se pergunta onde (CoW, 1inch ou as duas). */
    val renovaveis: List<Renovavel> = j.optJSONArray("renovaveis")?.objetos()?.map(::Renovavel) ?: emptyList()
    val renovarComLivro: Boolean = j.optBoolean("renovarComLivro")
    /** A espera do "Renovar todas", dita antes de comecar, com os minutos das redes das ordens. */
    val esperaDeRenovar: String? = j.opcional("esperaDeRenovar")
    /** "Renovar todas" (16/12/2026): a faixa fixa "N ordens canceladas esperando ser recriadas" (ordens e antigas); nula sem nenhuma. */
    val recriar: JSONObject? = j.optJSONObject("recriar")
    /** As trocas tiradas sem criar a ordem nova (id da antiga, titulo, motivo), ate o dono dispensar. */
    val soltas: List<JSONObject> = j.optJSONArray("soltas")?.objetos() ?: emptyList()
    /** Bug hunt 5: quantas trocas em curso estao prontas (a prova lida). */
    val prontas: Int = j.optInt("prontas", 0)
    /** Item 2 de 18/12/2026: quantas trocas presas a pergunta do "Desistir" mostraria agora (0 ou 1). */
    val presas: Int = j.optInt("presas", 0)
}

/** O livro das ordens abertas, lido pelo nucleo; uma ordem criada ou cancelada pede leitura nova. */
object ControleDasOrdens {
    var retrato by mutableStateOf<RetratoDasOrdens?>(null)
        private set
    /** Sobe quando uma ordem foi criada ou cancelada: a lista na tela rele na hora. */
    var pedido by mutableIntStateOf(0)
        private set

    suspend fun ler(inicial: Boolean) {
        runCatching { trocar(RetratoDasOrdens(Api.objeto("ordens.lista", JSONObject().put("inicial", inicial)))) }
    }

    /** Sem ir a rede: so o que o livro ja tem (a ordem com cancelamento enviado sai na hora). */
    suspend fun mostrar() {
        runCatching { trocar(RetratoDasOrdens(Api.objeto("ordens.retrato"))) }
    }

    /**
     * Bug hunt 5: a conta das trocas prontas mudou (a leitura delas terminou): a pergunta da abertura le de novo.
     * Item 2 de 18/12/2026: a das presas tambem, venha da leitura ou do retrato sem rede (a lista que volta a tela). A janela de
     * 30 minutos do "Desistir" so se cumpre com o app destravado, e antes a pergunta so era pedida na troca de carteira, na
     * volta ao app ou com as prontas mudando: quase nunca.
     */
    private fun trocar(novo: RetratoDasOrdens) {
        val antes = retrato
        retrato = novo
        if (antes != null && (antes.prontas != novo.prontas || antes.presas != novo.presas)) FilaDeRenovacao.trocasConferidas += 1
    }

    fun reler() { pedido++ }
}

