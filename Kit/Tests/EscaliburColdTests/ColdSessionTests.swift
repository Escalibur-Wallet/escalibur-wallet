import EscaliburCold
import Foundation
import Testing

/// A fria como sessao (decisao do dono, 29/11/2026): o link universal que abre a tela de encostar, e quando ele segue.
@Suite("Carteira fria: sessao aberta pelo link")
struct ColdSessionTests {
    @Test("So o link exato abre: https, o dominio, o caminho; consulta e fragmento nunca sao lidos")
    func link() throws {
        #expect(ColdOpenLink.matches(ColdOpenLink.url))
        #expect(ColdOpenLink.url.absoluteString == "https://escaliburwallet.com/cold/abrir")
        #expect(ColdOpenLink.matches(try #require(URL(string: "https://escaliburwallet.com/cold/abrir/"))))
        #expect(ColdOpenLink.matches(try #require(URL(string: "https://ESCALIBURWALLET.com/cold/abrir"))))
        // O que vier depois do caminho nao muda nada: o link nao carrega dado.
        #expect(ColdOpenLink.matches(try #require(URL(string: "https://escaliburwallet.com/cold/abrir?para=0xabc#x"))))
        for outro in ["http://escaliburwallet.com/cold/abrir", "https://www.escaliburwallet.com/cold/abrir",
                      "https://escaliburwallet.com.evil.com/cold/abrir", "https://evil.com/cold/abrir",
                      "https://escaliburwallet.com/cold/enviar", "https://escaliburwallet.com/cold/abrir/mais",
                      "https://escaliburwallet.com/cold", "https://user@escaliburwallet.com/cold/abrir",
                      "https://escaliburwallet.com:8443/cold/abrir", "escalibur://cold/abrir", "file:///cold/abrir"] {
            #expect(!ColdOpenLink.matches(try #require(URL(string: outro))), "\(outro)")
        }
    }

    private func estado(unlocked: Bool = true, active: Bool = true, busy: Bool = false, paired: Bool? = true,
                        sessionOpen: Bool = false, waited: TimeInterval = 1) -> ColdOpenGate.State {
        ColdOpenGate.State(unlocked: unlocked, active: active, busy: busy, paired: paired, sessionOpen: sessionOpen, waited: waited)
    }

    @Test("Sem pareamento: explica como conectar pela primeira vez, sem abrir o NFC")
    func semPareamento() {
        #expect(ColdOpenGate.decide(estado(paired: false)) == .explainPairing)
    }

    @Test("Com pareamento: so abre com o app ativo e destravado")
    func comPareamento() {
        #expect(ColdOpenGate.decide(estado()) == .open)
        #expect(ColdOpenGate.decide(estado(active: false)) == .wait)
        // O chaveiro ainda mudo: espera, nunca decide "sem pareamento" por engano.
        #expect(ColdOpenGate.decide(estado(paired: nil)) == .wait)
    }

    @Test("Travado ou na calculadora: o pedido espera o PIN ou o Face ID, e nada da fria aparece antes")
    func travadoEspera() {
        #expect(ColdOpenGate.decide(estado(unlocked: false)) == .wait)
        #expect(ColdOpenGate.decide(estado(unlocked: false, paired: false)) == .wait)
        #expect(ColdOpenGate.decide(estado(unlocked: false, sessionOpen: true)) == .wait)
        // Destravou: segue.
        #expect(ColdOpenGate.decide(estado(unlocked: true)) == .open)
    }

    @Test("Com outra tela ou outra leitura de NFC no meio: entra na fila e nao interrompe")
    func enfileira() {
        #expect(ColdOpenGate.decide(estado(busy: true)) == .wait)
        #expect(ColdOpenGate.decide(estado(busy: true, paired: false)) == .wait)
        #expect(ColdOpenGate.decide(estado(busy: false)) == .open)
    }

    @Test("Sessao ja aberta: so mostra a fria; pedido velho sai sem fazer nada")
    func abertaEVelho() {
        #expect(ColdOpenGate.decide(estado(sessionOpen: true)) == .showSession)
        #expect(ColdOpenGate.decide(estado(waited: ColdOpenGate.lifetime + 1)) == .drop)
        #expect(ColdOpenGate.decide(estado(unlocked: false, waited: ColdOpenGate.lifetime + 1)) == .drop)
    }
}
