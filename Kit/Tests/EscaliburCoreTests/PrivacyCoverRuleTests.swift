import Testing
@testable import EscaliburCore

/// A capa de privacidade nao cobre o app nas folhas do sistema que ele mesmo abre (Face ID, NFC), e cobre em todo o resto
/// (o defeito do iPhone de 29/11/2026: a calculadora aparecia atras do Face ID e da folha do NFC).
@Suite("Capa de privacidade nas folhas do proprio app")
struct PrivacyCoverRuleTests {
    @Test("Inatividade sem folha nossa cobre (Central de Controle, notificacao, seletor de apps)")
    func foreignInactivityCovers() {
        let rule = PrivacyCoverRule()
        #expect(rule.coversOnResignActive(at: 100))
        #expect(rule.coversOnEnterBackground())
    }

    @Test("Face ID aberto pelo app: a inatividade nao cobre; fechado, volta a cobrir")
    func ownSheetDoesNotCover() {
        var rule = PrivacyCoverRule()
        let faceID = rule.sheetWillOpen(at: 100)
        #expect(!rule.coversOnResignActive(at: 100.2))
        rule.sheetEnded(faceID)
        #expect(rule.coversOnResignActive(at: 103))
    }

    @Test("Sair do app durante uma folha nossa cobre no segundo plano")
    func backgroundAlwaysCovers() {
        var rule = PrivacyCoverRule()
        _ = rule.sheetWillOpen(at: 100)
        #expect(!rule.coversOnResignActive(at: 101))
        #expect(rule.coversOnEnterBackground())
    }

    @Test("Marca esquecida aberta nao segura a capa depois de 60 s")
    func stuckMarkExpires() {
        var rule = PrivacyCoverRule()
        _ = rule.sheetWillOpen(at: 100)
        #expect(!rule.coversOnResignActive(at: 160))
        #expect(rule.coversOnResignActive(at: 160.5))
    }

    @Test("Face ID seguido da folha do NFC: cada uma com a sua marca, e fechar uma nao solta a outra")
    func twoSheets() {
        var rule = PrivacyCoverRule()
        let faceID = rule.sheetWillOpen(at: 100)
        let nfc = rule.sheetWillOpen(at: 101)
        rule.sheetEnded(faceID)
        #expect(!rule.coversOnResignActive(at: 102))
        rule.sheetEnded(nfc)
        rule.sheetEnded(nfc)
        #expect(rule.coversOnResignActive(at: 102))
    }

    @Test("Relogio que volta (marca no futuro) nao segura a capa")
    func clockBackwards() {
        var rule = PrivacyCoverRule()
        _ = rule.sheetWillOpen(at: 500)
        #expect(rule.coversOnResignActive(at: 100))
    }
}
