import Foundation

/// As unicas chaves que o app grava em `UserDefaults`. O arquivo de preferencias
/// fica fora do cofre (nao e cifrado nem protegido ate o desbloqueio), entao nada
/// que diga respeito as carteiras, a saldos ou a enderecos entra aqui. verificar.sh
/// recusa `UserDefaults` e `@AppStorage` em qualquer outro arquivo.
enum Preferences {
    private static let installMarkKey = "instalacao.marcada"
    private static let receiptChoiceKey = "recebimento.escolhido"
    private static let priceAlertChoiceKey = "alertas.escolhido"
    private static let receiptOfferKey = "recebimento.oferta.vista"
    private static let updateAlarmKey = "versao.alarme"
    private static let releaseIssuedKey = "versao.lista.emitida"
    private static let updateTriedKey = "versao.tentou"
    private static let orphanSweepPrefix = "orfaos.varridos."

    /// Este app ja rodou nesta instalacao? Ver `KeyServices.firstLaunchCleanup`.
    static var installMarked: Bool {
        get { UserDefaults.standard.bool(forKey: installMarkKey) }
        set { UserDefaults.standard.set(newValue, forKey: installMarkKey) }
    }

    /// O aviso de recebimento ja foi ligado ou desligado (pelo dono ou pelo padrao)? So um
    /// sim ou nao: nada da carteira. Ver `ReceiptWatchView`.
    static var receiptWatchChosen: Bool {
        get { UserDefaults.standard.bool(forKey: receiptChoiceKey) }
        set { UserDefaults.standard.set(newValue, forKey: receiptChoiceKey) }
    }

    /// O dono ja mexeu no aviso de recebimento em Ajustes? So um sim ou nao. Ver
    /// `ReceiptWatchView`.
    static var receiptOfferSeen: Bool {
        get { UserDefaults.standard.bool(forKey: receiptOfferKey) }
        set { UserDefaults.standard.set(newValue, forKey: receiptOfferKey) }
    }

    /// Os alertas de preco ja foram ligados ou desligados (pelo dono ou pelo padrao)? So
    /// um sim ou nao. Ver `PriceAlertDefaults.enableByDefault`.
    static var priceAlertsChosen: Bool {
        get { UserDefaults.standard.bool(forKey: priceAlertChoiceKey) }
        set { UserDefaults.standard.set(newValue, forKey: priceAlertChoiceKey) }
    }

    /// A varredura dos registros sem carteira ja rodou neste build instalado? So um sim ou nao por build
    /// ("orfaos.varridos.21"): nada da carteira. Ver `AppSession.unlockUpdates`.
    static func orphanSweepDone(build: String) -> Bool {
        UserDefaults.standard.bool(forKey: orphanSweepPrefix + build)
    }

    static func markOrphanSweepDone(build: String) {
        UserDefaults.standard.set(true, forKey: orphanSweepPrefix + build)
    }

    /// O alarme da versao nao confirmada, guardado entre aberturas: o tipo e o numero da
    /// versao da loja ("nao-confirmada|1.0.1"), nada da carteira. Ver `UpdateGuard`.
    static var updateAlarm: String? {
        get { UserDefaults.standard.string(forKey: updateAlarmKey) }
        set { UserDefaults.standard.set(newValue, forKey: updateAlarmKey) }
    }

    /// A emissao da lista assinada mais nova que uma conferencia ja viu: uma lista mais antiga, servida de novo pelo site,
    /// nao empurra para atualizar. So uma data, nada da carteira. Ver `UpdateGuard`.
    static var releaseIssued: Date? {
        get { UserDefaults.standard.object(forKey: releaseIssuedKey) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: releaseIssuedKey) }
    }

    /// Quando o dono tocou "Atualizar agora" na tela obrigatoria, e em qual build instalado ("19|<segundos>"): a saida da
    /// tela vale 24 horas, mesmo que o sistema feche o app com a loja na frente. Nada da carteira. Ver `UpdateGuard`.
    static var updateTried: String? {
        get { UserDefaults.standard.string(forKey: updateTriedKey) }
        set { UserDefaults.standard.set(newValue, forKey: updateTriedKey) }
    }
}
