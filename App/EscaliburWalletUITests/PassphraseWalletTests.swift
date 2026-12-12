import XCTest

/// Seguranca, carteira com 25ª palavra: nasce da carteira selecionada, com uma
/// confirmacao, e vira a carteira em uso.
final class PassphraseWalletTests: XCTestCase {
    var shots: String? { ProcessInfo.processInfo.environment["ESCALIBUR_FOTOS"] }

    func shot(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let shots { try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(shots)/\(name).png")) }
    }

    func type(pin: String, in app: XCUIApplication) {
        for digit in pin {
            let key = app.buttons.matching(identifier: "tecla-\(digit)").firstMatch
            XCTAssertTrue(key.waitForExistence(timeout: 10), "tecla \(digit)")
            key.tap()
        }
    }

    func testCreatePassphraseWallet() {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-tela", "ajustes"]
        app.launch()
        let security = app.staticTexts["Segurança"]
        XCTAssertTrue(security.waitForExistence(timeout: 30))
        security.tap()
        // A linha da pagina Seguranca se chama so "Passphrase" (10/12/2026); a tela que ela abre segue "Carteira com passphrase".
        let row = app.staticTexts["Passphrase"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(app.staticTexts["Carteira com passphrase"].waitForExistence(timeout: 5))
        shot("q1-25a", app)
        // O passo a passo da passphrase, as quatro telas (16/10/2026).
        app.buttons["passphrase-como-funciona"].tap()
        XCTAssertTrue(app.staticTexts["Um cofre escondido nas mesmas palavras"].waitForExistence(timeout: 5))
        for index in 0..<4 {
            sleep(3)
            shot("q0-como-\(index + 1)", app)
            app.buttons[index < 3 ? "Próximo" : "Entendi"].tap()
        }
        XCTAssertTrue(app.staticTexts["Carteira com passphrase"].waitForExistence(timeout: 5))
        // Antes dos campos, a checagem do aparelho (pedido do dono, 16/10/2026).
        app.buttons["Continuar"].tap()
        app.passDeviceCheck()
        let entry = app.staticTexts["Digite a passphrase"].waitForExistence(timeout: 10)
        shot("q1b-digitar", app)
        XCTAssertTrue(entry)

        let fields = app.secureTextFields
        XCTAssertTrue(fields.element(boundBy: 0).waitForExistence(timeout: 5))
        fields.element(boundBy: 0).tap()
        fields.element(boundBy: 0).typeText("lanterna")
        // A repeticao aparece quando a primeira comeca a ser digitada (16/10/2026).
        let second = fields.element(boundBy: 1)
        XCTAssertTrue(second.waitForExistence(timeout: 5), "a repeticao deveria aparecer")
        let focused = NSPredicate(format: "hasKeyboardFocus == true")
        // O toque logo depois de digitar no primeiro campo as vezes chega durante a
        // animacao do teclado; um segundo toque resolve, como faria a pessoa.
        var waited = XCTWaiter.Result.timedOut
        for _ in 0..<2 where waited != .completed {
            second.tap()
            waited = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: focused, object: second)], timeout: 3)
        }
        XCTAssertEqual(waited, .completed, "tocar no segundo campo deveria pôr o teclado nele")
        second.typeText("lanterna")
        app.buttons["Abrir carteira"].tap()
        type(pin: "111111", in: app)

        // Carteira sem movimento: a conferencia "Esta carteira ainda nao foi usada" pergunta antes (desde 01/11/2026).
        // A busca le rede por rede, quatro de cada vez, sem prazo total: no simulador passa de 30 s (09/12/2026). Espera
        // a pergunta, ou a Carteira (com movimento, ela abre sozinha).
        let useIt = app.buttons["Usar esta carteira"]
        let walletName = app.staticTexts["Carteira principal com passphrase"]
        let deadline = Date().addingTimeInterval(120)
        while !useIt.exists && !walletName.exists && Date() < deadline { sleep(1) }
        if useIt.exists {
            shot("q1c-nao-usada", app)
            useIt.tap()
        }
        // Depois, a Carteira, com a carteira nova em uso (17/10/2026).
        XCTAssertTrue(walletName.waitForExistence(timeout: 30), "a carteira nova deveria abrir na Carteira")
        XCTAssertTrue(app.buttons["acao-receber"].exists, "deveria estar na tela Carteira")
        shot("q2-em-uso", app)
    }

    /// A folha da passphrase antes de mover saldo: a folga desligada, e ao ligar comeca em 5 minutos.
    func testPassphrasePromptGrace() {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-tela", "passphrase-envio"]
        app.launch()
        let toggle = app.switches["passphrase-folga"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 30))
        XCTAssertEqual(toggle.value as? String, "0")
        shot("p1-passphrase-folga-desligada", app)
        let frame = toggle.frame
        let inner = toggle.switches.firstMatch
        (inner.exists ? inner : toggle).tap()
        let five = app.buttons["5 min"]
        XCTAssertTrue(five.waitForExistence(timeout: 5))
        XCTAssertTrue(five.isSelected)
        // O interruptor fica no lugar ao ligar (pedido do dono, 17/10/2026).
        XCTAssertEqual(toggle.frame.minY, frame.minY, accuracy: 1, "o interruptor mudou de lugar ao ligar")
        app.buttons["15 min"].tap()
        shot("p2-passphrase-folga-15", app)
    }
}
