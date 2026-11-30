/// Conexoes deste iPhone que ficaram sem carteira no app. O pareamento grava a credencial no toque 3, antes do fim
/// (`ColdDevice+Pairing`), e a carteira so nasce depois de "Buscar as contas": quando a leitura nao chega ao fim, o
/// aparelho fica pareado e o app sem carteira. A tela de conectar parte daqui em vez de parear de novo.
public enum ColdPairingRecovery {
    /// Os aparelhos com credencial guardada neste iPhone e sem carteira fria na lista do app, na ordem do armazenamento.
    /// `walletDevices`: as chaves estaticas dos aparelhos que ja tem carteira.
    public static func orphanDevices(in credentials: any ColdCredentialStore, walletDevices: [[UInt8]]) async throws -> [[UInt8]] {
        try await credentials.pairingRecords()
            .map(\.deviceStaticPublicKey)
            .filter { !walletDevices.contains($0) }
    }

    /// "Recomecar a conexao": apaga a credencial deste iPhone para os aparelhos sem carteira, e so ela. Com `device`, so a
    /// daquele aparelho; sem, a de todos os que estao sem carteira. Aparelho com carteira nunca sai por aqui (esquecer uma
    /// carteira e pelos Ajustes dela). Na Escalibur Cold nada muda; o proximo pareamento e completo, com PIN e codigo.
    /// Devolve as chaves dos aparelhos esquecidos.
    @discardableResult
    public static func forgetOrphans(in credentials: any ColdCredentialStore, walletDevices: [[UInt8]],
                                     device: [UInt8]? = nil) async throws -> [[UInt8]] {
        let orphans = try await orphanDevices(in: credentials, walletDevices: walletDevices)
        let targets = device.map { wanted in orphans.filter { $0 == wanted } } ?? orphans
        for key in targets { try await credentials.remove(deviceStaticPublicKey: key) }
        return targets
    }
}
