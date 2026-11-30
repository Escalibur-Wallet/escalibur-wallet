import XCTest

/// O modo calculadora no simulador: travado, o app abre na calculadora, conta de verdade, o PIN
/// errado so mostra o numero, e o PIN certo abre a carteira inteira. Sair do app com "Assim que
/// sair do app" tranca, e o processo encerrado abre trancado. Com `-calculadora`, o modo e ligado
/// so pela marca do cofre (o simulador nao confere rosto), sem trocar o icone e sem o Face ID
/// cadastrado no app: o estado de defeito "Face ID desligado sem queda". O PIN certo mostra a tela que explica,
/// e so depois de "Continuar" o PIN de novo abre a carteira (revisao final, P2).
final class CalculatorModeTests: XCTestCase {
    var shots: String? { ProcessInfo.processInfo.environment["ESCALIBUR_FOTOS"] }

    func shot(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let shots { try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(shots)/\(name).png")) }
    }

    func type(_ keys: String, _ app: XCUIApplication) {
        let names: [Character: String] = ["+": "calc-mais", "-": "calc-menos", "*": "calc-vezes", "/": "calc-dividir", "=": "calc-igual",
                                          ",": "calc-virgula", "%": "calc-porcento", "s": "calc-sinal", "b": "calc-apagar", "c": "calc-ac"]
        for key in keys {
            let id = key.isNumber ? "calc-\(key)" : names[key]!
            let button = app.buttons[id]
            XCTAssertTrue(button.waitForExistence(timeout: 5), "tecla \(key)")
            button.tap()
        }
    }

    /// O PIN certo neste estado: a tela do Face ID desligado, "Continuar", e o PIN de novo.
    func enter(_ app: XCUIApplication, shot name: String? = nil) {
        type("c111111=", app)
        let proceed = app.buttons["calculadora-voltar"]
        XCTAssertTrue(proceed.waitForExistence(timeout: 20), "o PIN certo sem o Face ID mostra a tela, sem abrir")
        XCTAssertFalse(app.staticTexts["Carteira principal"].exists)
        if let name { shot(name, app) }
        proceed.tap()
        XCTAssertTrue(app.staticTexts["calculadora-visor"].waitForExistence(timeout: 5))
        type("c111111=", app)
    }

    func display(_ app: XCUIApplication) -> String {
        app.staticTexts["calculadora-visor"].label
    }

    /// Instalacao nova com a carteira de demonstracao e o modo ligado; o app fecha.
    func prepare() {
        let setup = XCUIApplication()
        setup.launchArguments = ["-reset", "-demo", "-calculadora"]
        setup.launch()
        XCTAssertTrue(setup.staticTexts["Carteira principal"].waitForExistence(timeout: 40))
        setup.terminate()
    }

    func testLockedOpensOnTheCalculatorAndTheRightPINOpensTheWallet() {
        prepare()
        // Processo encerrado: abre trancado, direto na calculadora, sem a tela do PIN.
        let app = XCUIApplication()
        app.launchArguments = []
        app.launch()
        XCTAssertTrue(app.staticTexts["calculadora-visor"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["Esqueci o PIN"].exists, "a tela do PIN nao aparece no modo")
        shot("calc-1-zero", app)

        // Conta de verdade.
        type("12*3+4=", app)
        XCTAssertEqual(display(app), "40")
        shot("calc-2-conta", app)
        type("c0,1+0,2=", app)
        XCTAssertEqual(display(app), "0,3")

        // PIN errado: o visor mostra o proprio numero, nada mais.
        type("c111112=", app)
        sleep(2)
        XCTAssertEqual(display(app), "111.112")
        XCTAssertTrue(app.staticTexts["calculadora-visor"].exists)
        shot("calc-3-pin-errado", app)

        // PIN certo: a tela do Face ID desligado e, depois dela, a carteira completa.
        enter(app, shot: "calc-9-face-desligado")
        XCTAssertTrue(app.staticTexts["Carteira principal"].waitForExistence(timeout: 20), "o PIN certo abre a carteira")
        XCTAssertTrue(app.tabBars.buttons["Ajustes"].exists, "a carteira inteira, com as abas")
    }

    func testLeavingTheAppLocksWithTheShortestOption() {
        prepare()
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["calculadora-visor"].waitForExistence(timeout: 15))
        enter(app)
        XCTAssertTrue(app.staticTexts["Carteira principal"].waitForExistence(timeout: 20))
        // "Assim que sair do app": ir para a tela de inicio e voltar mostra a calculadora zerada.
        XCUIDevice.shared.press(.home)
        sleep(2)
        app.activate()
        XCTAssertTrue(app.staticTexts["calculadora-visor"].waitForExistence(timeout: 10))
        XCTAssertEqual(display(app), "0")
    }

    func testSettingsScreensWithTheModeOn() {
        prepare()
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["calculadora-visor"].waitForExistence(timeout: 15))
        enter(app)
        XCTAssertTrue(app.staticTexts["Carteira principal"].waitForExistence(timeout: 20))
        app.tabBars.buttons["Ajustes"].tap()
        let security = app.buttons["Segurança"].firstMatch
        XCTAssertTrue(security.waitForExistence(timeout: 5))
        security.tap()
        let row = app.buttons["ajustes-calculadora"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        shot("calc-4-seguranca", app)
        row.tap()
        XCTAssertTrue(app.buttons["calculadora-desligar"].waitForExistence(timeout: 5))
        shot("calc-5-modo-ligado", app)
        app.buttons["calculadora-icone"].tap()
        XCTAssertTrue(app.buttons["calculadora-usar-icone"].waitForExistence(timeout: 5))
        shot("calc-6-trocar-icone", app)
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["calculadora-desligar"].tap()
        XCTAssertTrue(app.buttons["calculadora-desligar-confirmar"].waitForExistence(timeout: 5))
        shot("calc-7-desligar", app)
    }

    func testExplanationScreens() {
        let setup = XCUIApplication()
        setup.launchArguments = ["-reset", "-demo"]
        setup.launch()
        XCTAssertTrue(setup.staticTexts["Carteira principal"].waitForExistence(timeout: 40))
        setup.tabBars.buttons["Ajustes"].tap()
        let security = setup.buttons["Segurança"].firstMatch
        XCTAssertTrue(security.waitForExistence(timeout: 5))
        security.tap()
        let row = setup.buttons["ajustes-calculadora"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        for index in 1...5 {
            XCTAssertTrue(setup.buttons["calculadora-continuar"].waitForExistence(timeout: 5))
            shot("calc-intro-\(index)", setup)
            setup.buttons["calculadora-continuar"].tap()
        }
        XCTAssertTrue(setup.buttons["calculadora-ligar"].waitForExistence(timeout: 5))
        shot("calc-intro-6", setup)
        // Sem o Face ID ligado no app, ligar e recusado antes do PIN.
        setup.buttons["calculadora-ligar"].tap()
        XCTAssertTrue(setup.buttons["Entendi"].waitForExistence(timeout: 5))
        shot("calc-intro-recusa", setup)
    }
}

/// So as fotos: a tela do Face ID que mudou (so quem acertou o PIN chega nela).
final class CalculatorNoticeShotTests: XCTestCase {
    func testFaceChangedScreen() {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-calculadora", "-tela", "calculadora-aviso"]
        app.launch()
        let back = app.buttons["calculadora-voltar"]
        XCTAssertTrue(back.waitForExistence(timeout: 40))
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["ESCALIBUR_FOTOS"] {
            try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(dir)/calc-8-face-mudou.png"))
        }
        back.tap()
        XCTAssertTrue(app.staticTexts["calculadora-visor"].waitForExistence(timeout: 5))
    }
}
