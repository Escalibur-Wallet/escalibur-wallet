import Foundation

/// O link universal que abre a sessao da Escalibur Cold (decisao do dono, 29/11/2026): o firmware mostra
/// `https://escaliburwallet.com/cold/abrir` numa etiqueta NDEF, o iPhone le em segundo plano e oferece "Abrir no Escalibur".
/// O link nao carrega dado nenhum: o caminho so diz "abra a tela de encostar". Consulta, fragmento e qualquer outra parte do
/// endereco nunca sao lidos, e o link nunca dispara nada sozinho (quem decide o que acontece e `ColdOpenGate`).
public enum ColdOpenLink {
    public static let host = "escaliburwallet.com"
    public static let path = "/cold/abrir"
    public static let url = URL(string: "https://\(host)\(path)")!

    /// So o link exato: https, o dominio sem subdominio, sem usuario, senha nem porta, e o caminho (com ou sem a barra final).
    public static func matches(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.host?.lowercased() == host,
              url.user == nil, url.password == nil, url.port == nil else { return false }
        let path = url.path
        return path == Self.path || path == Self.path + "/"
    }
}

/// O que fazer com um pedido do link, olhando o app agora. Puro: o app passa o estado e repete a pergunta ate a resposta nao
/// ser `wait`.
public enum ColdOpenGate {
    public struct State: Sendable, Equatable {
        /// O app destravado (fora da tela do PIN e da calculadora).
        public var unlocked: Bool
        /// O app ativo, na frente.
        public var active: Bool
        /// Outra tela por cima (folha, tela cheia, Face ID) ou outra leitura de NFC em andamento.
        public var busy: Bool
        /// Este iPhone tem a credencial de alguma Escalibur Cold. Nil: ainda nao deu para ler o chaveiro.
        public var paired: Bool?
        /// A sessao da fria ja esta aberta.
        public var sessionOpen: Bool
        /// Quanto tempo o pedido espera, em segundos no relogio monotono.
        public var waited: TimeInterval

        public init(unlocked: Bool, active: Bool, busy: Bool, paired: Bool?, sessionOpen: Bool, waited: TimeInterval) {
            self.unlocked = unlocked
            self.active = active
            self.busy = busy
            self.paired = paired
            self.sessionOpen = sessionOpen
            self.waited = waited
        }
    }

    public enum Decision: Sendable, Equatable {
        /// Espera: travado (o PIN ou o Face ID primeiro, sem mostrar nada da fria), no fundo, ou com outra tela ou leitura no
        /// meio (o pedido entra na fila e nao interrompe ninguem).
        case wait
        /// "Encoste para abrir": a tela de encostar, com a folha do NFC.
        case open
        /// Sem pareamento: a tela que explica como conectar pela primeira vez.
        case explainPairing
        /// A sessao ja esta aberta: so avisa, na aba da carteira, sem trocar a carteira em uso.
        case showSession
        /// O pedido ficou velho esperando: sai sem fazer nada.
        case drop
    }

    /// Um pedido do link vale por 10 minutos: destravar horas depois nao abre a tela de encostar do nada.
    public static let lifetime: TimeInterval = 600

    public static func decide(_ state: State) -> Decision {
        guard state.waited <= lifetime else { return .drop }
        guard state.unlocked, state.active, !state.busy, let paired = state.paired else { return .wait }
        if state.sessionOpen { return .showSession }
        return paired ? .open : .explainPairing
    }
}
