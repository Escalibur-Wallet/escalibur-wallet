import EscaliburChains
import EscaliburCore
import EscaliburEngines
import EscaliburKeys
import EscaliburNetwork
import SwiftUI

/// As contas que o aviso de recebimento confere: as das carteiras que podem receber, nas
/// redes ligadas, so os enderecos publicos. As de so observar ficam de fora (pedido do dono,
/// 02/11/2026): em geral e a carteira fria, e conferi-la junto ligaria as duas no provedor.
///
/// A carteira com passphrase fica de fora (auditoria 4, C7-03): o arquivo do aviso abre
/// com o iPhone bloqueado depois do primeiro desbloqueio, e com ela nele quem extrai os
/// dados do aparelho nesse estado acha a carteira que o dono quis esconder. A que ainda nao
/// tem copia conferida tambem: ela nao recebe.
enum ReceiptAccounts {
    @MainActor
    static func all(_ session: AppSession) -> [ReceiptWatchFile.Account] {
        let disabled = session.metadata.settings.disabledChainIDs
        var out: [ReceiptWatchFile.Account] = []
        var seen: [String: Int] = [:]
        // A com passphrase fica fora, como a regra de privacidade da quente, e a fria tambem: ela so existe na sessao, e o
        // arquivo do aviso abre com o iPhone bloqueado (decisao do dono, 29/11/2026).
        for wallet in session.metadata.wallets where wallet.signs && !wallet.silentWallet && wallet.hasBackup {
            for account in wallet.accounts {
                guard let chain = Chain.all.first(where: { $0.id == account.chainID }), !disabled.contains(chain.id) else { continue }
                // A conta com outra chave no controle (a da Tron, e a das outras redes desde a auditoria 8) nao recebe por caminho nenhum.
                guard wallet.receives(on: chain) else { continue }
                let addresses = Self.addresses(for: account, chain: chain, usage: wallet.utxoUsage[chain.id])
                guard seen["\(chain.id)|\(account.address)"] == nil else { continue }
                seen["\(chain.id)|\(account.address)"] = out.count
                out.append(.init(chainID: chain.id, addresses: addresses, owner: owner(chain, account.address)))
            }
        }
        return out
    }

    /// Nas redes UTXO, so o recebimento: os dois ultimos enderecos usados e o proximo.
    static func addresses(for account: DerivedAccount, chain: Chain, usage: UTXOUsage?) -> [String] {
        guard chain.family == .utxo, let xpub = account.accountXPub else { return [account.address] }
        let out = (usage ?? UTXOUsage()).receiptIndices.compactMap { index -> String? in
            guard let key = try? xpub.derive([0, UInt32(index)]) else { return nil }
            return try? Address.from(publicKey: key.publicKey, chain: chain)
        }
        return out.isEmpty ? [account.address] : out
    }

    /// A conta no arquivo sem o endereco: 8 bytes do SHA-256 da rede e do primeiro endereco.
    static func owner(_ chain: Chain, _ address: String) -> String {
        Hex.encode(Array(Hash.sha256(Array("\(chain.id)|\(address)".utf8)).prefix(8)))
    }

    /// Muda quando as contas mudam: carteira nova, rede ligada ou desligada, endereco
    /// UTXO novo, copia conferida (a carteira passa a poder receber). Barato: sem derivar
    /// endereco.
    @MainActor
    static func signature(_ session: AppSession) -> String {
        // Os enderecos e as marcas entram pelo digesto: a conta TON que passa para a W5, ou uma marca que entra ou sai, regrava o
        // arquivo na hora, e nao so no proximo destravar (auditoria 8, 14/11/2026).
        let wallets = session.metadata.wallets.map { wallet in
            let accounts = wallet.accounts.map { "\($0.chainID)=\($0.address)" }.sorted().joined(separator: ";")
            let marks = (wallet.foreignControl ?? [:]).keys.sorted().joined(separator: ";") + (wallet.tronForeignControl == true ? ";tron" : "")
            let digest = Hex.encode(Array(Hash.sha256(Array((accounts + "|" + marks).utf8)).prefix(8)))
            return "\(wallet.id):\(digest):\(wallet.hasBackup):" + wallet.utxoUsage.map { "\($0.key)\($0.value.receiveUsed)/\($0.value.changeUsed)" }.sorted().joined()
        }
        return wallets.joined(separator: ",") + "|" + session.metadata.settings.disabledChainIDs.sorted().joined(separator: ",")
    }
}

/// Ajustes: avisar quando receber moeda, sem servidor.
struct ReceiptWatchView: View {
    @Environment(AppSession.self) private var session
    @State private var file = ReceiptWatchFile()
    @State private var denied = false
    /// Modo calculadora (pedido do dono, 17/12/2026): desligado e travado na tela, com uma nota. O arquivo gravado nao muda:
    /// a escolha volta quando o modo sai.
    private var silenced: Bool { session.calculatorMode }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(spacing: Space.xs) {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(Palette.ink)
                        .frame(width: 64, height: 64)
                        .background(Circle().fill(Palette.control))
                    Text("Aviso de recebimento").typeStyle(.title).foregroundStyle(Palette.ink).padding(.top, Space.xs)
                    Text("O próprio iPhone confere o saldo das suas contas e avisa quando entra moeda. Sem servidor da Escalibur no caminho.")
                        .typeStyle(.body).foregroundStyle(Palette.inkSoft).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity).multilineTextAlignment(.center)
                .padding(.horizontal, Space.gutter).padding(.top, Space.md)

                SettingsGroup {
                    Toggle(isOn: Binding(get: { file.enabled && !silenced }, set: { if !silenced { setEnabled($0) } })) {
                        label("bell", String(localized: "Avisar quando receber moeda"))
                    }
                    .tint(Palette.success)
                    .disabled(silenced)
                    .padding(.horizontal, Space.md).frame(minHeight: Height.rowCompact)
                    .accessibilityIdentifier("recebimento-ligar")
                    if file.enabled, !silenced {
                        Toggle(isOn: Binding(get: { file.showDetails }, set: { on in
                            file.showDetails = on
                            Task { await ReceiptWatchCenter.shared.setShowDetails(on) }
                        })) {
                            label("text.bubble", String(localized: "Valor e moeda no aviso"), file.showDetails ? String(localized: "Ex.: Recebeu 100 USDT, na Tron") : String(localized: "A tela bloqueada só diz que entrou moeda"))
                        }
                        .tint(Palette.success)
                        .padding(.horizontal, Space.md).frame(minHeight: Height.rowCompact)
                    }
                }
                .padding(.top, Space.lg)

                if silenced { CalculatorSilencedNote().padding(.horizontal, Space.gutter).padding(.top, Space.sm) }

                if denied, !silenced {
                    Banner(kind: .caution, title: String(localized: "As notificações da Escalibur estão desligadas no iPhone."),
                           message: String(localized: "Ligue em Ajustes do iPhone, Notificações, Escalibur."),
                           actionTitle: String(localized: "Abrir Ajustes do iPhone")) {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    .padding(.horizontal, Space.gutter).padding(.top, Space.sm)
                }

                VStack(alignment: .leading, spacing: Space.sm) {
                    note(String(localized: "Por segurança, a Escalibur não tem servidor: não existe ninguém para avisar o iPhone na hora em que a moeda chega. Quem confere é o próprio iPhone, quando o iOS deixa: algumas vezes por hora em uso, menos parado ou com pouca bateria. Por isso o aviso pode chegar alguns minutos depois. Com o app aberto, a conferência é a cada 2 minutos."))
                    note(ReceiptWatchOffer.price)
                    note(String(localized: "Cada conferência consulta os provedores de cada rede com os endereços das suas carteiras, do IP em que o iPhone estiver. Nas redes como o Bitcoin, só o próximo endereço de recebimento e os dois últimos usados."))
                    note(String(localized: "Carteiras de só observar, carteiras com passphrase e carteiras com as palavras ainda não confirmadas ficam de fora. Desligar apaga o arquivo."))
                    note(String(localized: "Contam a moeda de cada rede e os tokens da lista conferida. Token fora da lista não avisa: é por ele que chega o spam."))
                }
                .padding(.horizontal, Space.gutter).padding(.top, Space.lg)
            }
            .padding(.bottom, Space.xl)
        }
        .background(Palette.void.ignoresSafeArea())
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            file = await ReceiptWatchCenter.shared.file()
            denied = file.enabled ? await PriceAlertCenter.permissionDenied() : false
        }
    }

    private func setEnabled(_ on: Bool) {
        Preferences.receiptWatchChosen = true
        Preferences.receiptOfferSeen = true
        file.enabled = on
        guard on else {
            denied = false
            Task { await ReceiptWatchCenter.shared.disable() }
            return
        }
        let accounts = ReceiptAccounts.all(session)
        Task {
            guard await PriceAlertCenter.requestPermission() else {
                denied = true
                file.enabled = false
                return
            }
            denied = false
            // O valor e a moeda comecam desligados: a tela bloqueada so diz que entrou moeda, e o
            // dono liga se quiser (pedido do dono, 02/11/2026).
            await ReceiptWatchCenter.shared.enable(accounts: accounts)
            // A primeira leitura (a que marca o saldo de partida) segue por baixo, so com uma carteira comum aberta e pelo
            // intervalo da troca (auditoria de 17/12/2026, M-1).
            ReceiptForegroundCheck.run(session: session, force: true)
            file = await ReceiptWatchCenter.shared.file()
        }
    }

    private func label(_ icon: String, _ title: String, _ subtitle: String? = nil) -> some View {
        HStack(spacing: Space.sm) {
            Image(systemName: icon).font(.system(size: 16, weight: .medium)).foregroundStyle(Palette.inkSoft).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).typeStyle(.body).foregroundStyle(Palette.ink)
                if let subtitle { Text(subtitle).typeStyle(.note).foregroundStyle(Palette.inkSoft) }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).typeStyle(.note).foregroundStyle(Palette.inkMuted).fixedSize(horizontal: false, vertical: true)
    }
}

/// O preco do aviso de recebimento, dito em Ajustes, Aviso de recebimento, onde ele liga. A
/// folha que oferecia o aviso saiu (pedido do dono, 17/10/2026), e ele nao liga mais sozinho
/// (auditoria de privacidade, 22/10/2026).
enum ReceiptWatchOffer {
    static var price: String {
        String(localized: "Para conferir com o iPhone bloqueado, os endereços públicos das suas carteiras e o último saldo visto de cada moeda ficam num arquivo à parte, que abre depois do primeiro desbloqueio do iPhone, fora dos dados cifrados da carteira. Quem extrair os dados de um iPhone nesse estado lê esses endereços. Nenhuma chave, frase ou nome de carteira entra nele.")
    }
}

