import XCTest

/// O modo calculadora no simulador: travado, o app abre na calculadora, conta de verdade, o PIN
/// errado so mostra o numero, e o PIN certo abre a carteira inteira. Sair do app com "Assim que
/// sair do app" tranca, e o processo encerrado abre trancado. Com `-calculadora`, o modo e ligado
/// so pela marca do cofre (o simulador nao confere rosto), sem trocar o icone e sem o Face ID
/// cadastrado no app: o estado de defeito "Face ID desligado sem queda". O PIN certo mostra a tela que explica,
/// e so depois de "Continuar" o PIN de novo abre a carteira (revisao final, P2).
///
/// Nada da carteira por cima da calculadora (10/12/2026): a folha, a tela cheia, o alerta, o menu e o teclado abertos ao
/// sair fecham ao travar, e nao voltam depois do PIN.
///
/// Uma chance por abertura (10/12/2026): o PIN so vale como a primeira coisa digitada depois de a
/// calculadora aparecer (abrir o app, voltar do fundo, travar, ou o "Continuar" da tela que explica).
/// Nada de "c" antes do PIN: o C tambem gasta a chance.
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

    /// O PIN certo neste estado, com a calculadora recem-aberta (armada): a tela do Face ID
    /// desligado, "Continuar" (que arma de novo), e o PIN de novo.
    func enter(_ app: XCUIApplication, shot name: String? = nil) {
        type("111111=", app)
        let proceed = app.buttons["calculadora-voltar"]
        XCTAssertTrue(proceed.waitForExistence(timeout: 20), "o PIN certo sem o Face ID mostra a tela, sem abrir")
        XCTAssertFalse(app.staticTexts["Carteira principal"].exists)
        if let name { shot(name, app) }
        proceed.tap()
        XCTAssertTrue(app.staticTexts["calculadora-visor"].waitForExistence(timeout: 5))
        type("111111=", app)
    }

    /// Sai para a tela de inicio e volta: a calculadora aparece de novo, zerada e armada.
    func leaveAndReturn(_ app: XCUIApplication) {
        XCUIDevice.shared.press(.home)
        sleep(2)
        app.activate()
        XCTAssertTrue(app.staticTexts["calculadora-visor"].waitForExistence(timeout: 10))
        XCTAssertEqual(display(app), "0")
    }

    /// O PIN certo que nao pode abrir nada: o visor so mostra o numero, sem a tela que explica.
    func assertIgnored(_ keys: String, shows number: String, _ app: XCUIApplication, _ why: String) {
        type(keys, app)
        XCTAssertFalse(app.buttons["calculadora-voltar"].waitForExistence(timeout: 4), why)
        XCTAssertFalse(app.staticTexts["Carteira principal"].exists, why)
        XCTAssertEqual(display(app), number, why)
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
        // Depois das contas, nem o PIN certo vale nesta abertura.
        assertIgnored("c111111=", shows: "111.111", app, "depois de usar a calculadora, o PIN so vale na proxima abertura")

        // PIN errado, na abertura seguinte: o visor mostra o proprio numero, nada mais.
        leaveAndReturn(app)
        type("111112=", app)
        sleep(2)
        XCTAssertEqual(display(app), "111.112")
        XCTAssertTrue(app.staticTexts["calculadora-visor"].exists)
        shot("calc-3-pin-errado", app)

        // PIN certo, na abertura seguinte: a tela do Face ID desligado e, depois dela, a carteira completa.
        leaveAndReturn(app)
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

    /// Uma chance por abertura: o exemplo do dono (um digito antes do PIN) e as teclas que gastam a
    /// chance. So sair do app e voltar arma de novo. Nenhuma destas tentativas e errada: so a ultima
    /// chega ao cofre.
    func testOneChancePerOpening() {
        prepare()
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["calculadora-visor"].waitForExistence(timeout: 15))
        // O exemplo do dono: um digito antes do PIN gasta a chance (7 digitos nao sao tentativa).
        assertIgnored("8111111=", shows: "8.111.111", app, "um digito antes do PIN")
        assertIgnored("111111=", shows: "111.111", app, "o PIN logo depois")
        assertIgnored("c111111=", shows: "111.111", app, "o PIN depois do C")
        // O apagar tambem gasta a chance: errou um digito, sai e volta.
        leaveAndReturn(app)
        assertIgnored("1111112b=", shows: "111.111", app, "o PIN com um digito apagado")
        // O "=" sozinho logo ao abrir tambem.
        leaveAndReturn(app)
        assertIgnored("=111111=", shows: "111.111", app, "o PIN depois de um = sozinho")
        // Sair e voltar arma: o PIN como a primeira coisa digitada chega ao cofre.
        leaveAndReturn(app)
        enter(app)
        XCTAssertTrue(app.staticTexts["Carteira principal"].waitForExistence(timeout: 20), "o PIN certo, primeiro, abre a carteira")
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

    // MARK: Nada da carteira por cima da calculadora (relato do dono, 10/12/2026)
    //
    // Sair do app com uma folha, tela cheia, alerta, menu ou teclado aberto e voltar: so a calculadora, e nenhum elemento do
    // que estava aberto na arvore. Depois do PIN, a carteira abre sem ele (o que estava aberto fecha ao travar).

    /// A carteira aberta pela calculadora, com "Assim que sair do app".
    func openWallet() -> XCUIApplication {
        prepare()
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["calculadora-visor"].waitForExistence(timeout: 15))
        enter(app)
        XCTAssertTrue(app.staticTexts["Carteira principal"].waitForExistence(timeout: 20))
        return app
    }

    /// Sai com `left` na tela, volta e confere: so a calculadora, zerada e tocavel, sem `left`, sem a carteira, sem teclado
    /// e sem alerta. Depois do PIN, a carteira sem `left`.
    func assertNothingOnTop(_ app: XCUIApplication, left: XCUIElement, _ what: String) {
        XCUIDevice.shared.press(.home)
        sleep(2)
        app.activate()
        let visor = app.staticTexts["calculadora-visor"]
        XCTAssertTrue(visor.waitForExistence(timeout: 10), "\(what): a calculadora nao voltou")
        XCTAssertEqual(display(app), "0")
        XCTAssertFalse(left.exists, "\(what) ficou por cima da calculadora")
        XCTAssertFalse(app.staticTexts["Carteira principal"].exists, "\(what): a carteira ficou na arvore")
        XCTAssertFalse(app.tabBars.firstMatch.exists, "\(what): as abas ficaram na arvore")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "\(what): o teclado ficou por cima da calculadora")
        XCTAssertFalse(app.buttons["safe-q"].exists || app.buttons["safe-1"].exists, "\(what): o Safe Keyboard ficou por cima")
        XCTAssertFalse(app.alerts.firstMatch.exists, "\(what): um alerta ficou por cima")
        // Nada cobre as teclas: a do "=" e a do "0" recebem o toque.
        XCTAssertTrue(app.buttons["calc-igual"].isHittable, "\(what): algo cobre a calculadora")
        XCTAssertTrue(app.buttons["calc-0"].isHittable, "\(what): algo cobre a calculadora")
        shot("calc-volta-\(what)", app)
        // Um segundo depois, de novo: a folha que fecha atrasada (ou volta) apareceria agora.
        sleep(1)
        XCTAssertFalse(left.exists, "\(what) apareceu depois, por cima da calculadora")
        XCTAssertFalse(app.alerts.firstMatch.exists, "\(what): um alerta apareceu depois")

        enter(app)
        XCTAssertTrue(app.staticTexts["Carteira principal"].waitForExistence(timeout: 20) || app.tabBars.firstMatch.waitForExistence(timeout: 5),
                      "\(what): o PIN certo nao abriu a carteira")
        sleep(1)
        XCTAssertFalse(left.exists, "\(what) voltou depois do PIN")
        XCTAssertFalse(app.alerts.firstMatch.exists, "\(what): um alerta voltou depois do PIN")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "\(what): o teclado voltou depois do PIN")
    }

    /// A folha do Receber (endereco, QR): o relato do dono.
    func testReceiveSheetClosesWhenLeaving() {
        let app = openWallet()
        let receive = app.buttons["acao-receber"].firstMatch
        XCTAssertTrue(receive.waitForExistence(timeout: 10))
        receive.tap()
        let usdt = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'USDT'")).firstMatch
        XCTAssertTrue(usdt.waitForExistence(timeout: 10), "a folha do Receber nao abriu")
        assertNothingOnTop(app, left: usdt, "receber")
    }

    /// A tela cheia do envio (`Router.flow`, que reabria sozinha depois do PIN).
    func testSendFlowClosesWhenLeaving() {
        let app = openWallet()
        let send = app.buttons["Enviar"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 10))
        send.tap()
        let picker = app.staticTexts["Escolha o que enviar"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10), "o envio nao abriu")
        assertNothingOnTop(app, left: picker, "envio")
    }

    /// A folha das carteiras com o alerta de renomear por cima, e o teclado do campo do alerta: tres camadas de uma vez.
    func testSheetWithAlertAndKeyboardClosesWhenLeaving() {
        let app = openWallet()
        app.buttons["carteira-nome"].tap()
        let rename = app.buttons["Editar o nome de Carteira principal"]
        XCTAssertTrue(rename.waitForExistence(timeout: 10), "a folha das carteiras nao abriu")
        rename.tap()
        let alert = app.alerts["Nome da carteira"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "o alerta de renomear nao abriu")
        let field = alert.textFields.firstMatch
        if field.exists { field.tap() }
        assertNothingOnTop(app, left: alert, "alerta")
        XCTAssertFalse(rename.exists, "a folha das carteiras voltou depois do PIN")
    }

    /// O teclado do iPhone aberto na busca do Mercado.
    func testKeyboardClosesWhenLeaving() {
        let app = openWallet()
        app.tabBars.buttons["Mercado"].tap()
        let search = app.textFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 20))
        search.tap()
        search.typeText("bit")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "o teclado nao abriu")
        assertNothingOnTop(app, left: app.keyboards.firstMatch, "teclado")
    }

    /// O menu das redes no Suporte (um `Menu` do sistema, aberto).
    func testMenuClosesWhenLeaving() {
        let app = openWallet()
        app.tabBars.buttons["Ajustes"].tap()
        let support = app.buttons["ajustes-suporte"]
        var tries = 0
        while !support.waitForExistence(timeout: 3) && tries < 8 { app.swipeUp(); tries += 1 }
        support.tap()
        app.buttons["suporte-assunto-transfer"].tap()
        XCTAssertTrue(app.staticTexts["Em qual rede?"].waitForExistence(timeout: 5))
        // O botao do menu ("Nao sei") nasce embaixo do "Enviar ao suporte", que flutua no rodape: o toque no centro dele caia
        // no botao do rodape, desligado, e o menu nao abria (rodada de 11/12/2026, visto no video). Rola ate ele ficar acima.
        let menu = app.buttons["Não sei"].firstMatch
        let footer = app.buttons["suporte-enviar"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        for _ in 0..<5 where menu.frame.maxY > footer.frame.minY - 8 { app.scrollViews.firstMatch.swipeUp(velocity: .slow) }
        menu.tap()
        // Os itens do menu do sistema: botoes na arvore (as redes de `Chain.all`, e "Nao sei" de novo).
        let option = app.buttons["Solana"].firstMatch
        if !option.waitForExistence(timeout: 5) { menu.tap() }
        XCTAssertTrue(option.waitForExistence(timeout: 5), "o menu das redes nao abriu")
        assertNothingOnTop(app, left: option, "menu")
    }

    /// A folha de adicionar moeda (Gerenciar ativos, Adicionar moeda), com o teclado no campo do contrato.
    func testAddCoinSheetClosesWhenLeaving() {
        let app = openWallet()
        let manage = app.buttons["gerenciar-ativos"]
        XCTAssertTrue(manage.waitForExistence(timeout: 10))
        for _ in 0..<3 where !app.staticTexts["Moedas custom"].waitForExistence(timeout: 1) {
            manage.tap()
            _ = app.staticTexts["Moedas custom"].waitForExistence(timeout: 4)
        }
        let add = app.buttons["adicionar-moeda"]
        for _ in 0..<6 where !add.isHittable { app.swipeUp() }
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        add.tap()
        let field = app.descendants(matching: .any)["campo-endereco"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "a folha de adicionar moeda nao abriu")
        field.tap()
        assertNothingOnTop(app, left: field, "adicionar-moeda")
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
