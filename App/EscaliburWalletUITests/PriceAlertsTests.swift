import XCTest

/// Alertas de preco: ligar (com a permissao do iOS), escolher uma moeda, e o sino na
/// pagina da moeda aberta pelo mesmo caminho do toque numa notificacao.
final class PriceAlertsTests: XCTestCase {
    var shots: String? { ProcessInfo.processInfo.environment["ESCALIBUR_FOTOS"] }

    func shot(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let shots { try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(shots)/\(name).png")) }
    }

    /// A permissao de notificar aparece so na primeira vez neste simulador.
    func allowNotificationsIfAsked() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for title in ["Permitir", "Allow"] {
            let button = springboard.buttons[title]
            if button.waitForExistence(timeout: 3) {
                button.tap()
                return
            }
        }
    }

    /// Aviso de recebimento: ligar nao liga junto o valor e a moeda (pedido do dono, 02/11/2026).
    func testReceiptDetailsStartOff() {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-tela", "aviso"]
        app.launch()
        let toggle = app.switches["recebimento-ligar"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 30))
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        allowNotificationsIfAsked()
        let details = app.switches.matching(NSPredicate(format: "label BEGINSWITH 'Valor e moeda no aviso'")).firstMatch
        XCTAssertTrue(details.waitForExistence(timeout: 10), "a opcao do valor nao apareceu")
        XCTAssertEqual(details.value as? String, "0", "o valor e a moeda vieram ligados")
        shot("r1-recebimento-ligado", app)
    }

    func testEnableAndPickCoin() {
        let app = XCUIApplication()
        // A lista do Mercado vem das respostas gravadas (`-rede-gravada`): o limite do CoinGecko ao vivo derrubava este teste.
        let recorded = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/rede-gravada")
        app.launchArguments = ["-reset", "-demo", "-tela", "ajustes", "-rede-gravada", recorded.path]
        app.launch()
        let row = app.buttons["ajustes-alertas"]
        XCTAssertTrue(row.waitForExistence(timeout: 30))
        XCTAssertTrue(app.staticTexts["Desligados"].exists, "comeca desligado")
        row.tap()

        let toggle = app.switches["alertas-ligar"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        shot("a1-desligado", app)
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        allowNotificationsIfAsked()
        XCTAssertTrue(app.staticTexts["Quando avisar"].waitForExistence(timeout: 10), "ligado, as regras aparecem")
        // Ligados, os alertas ja vem com as moedas de sempre (Bitcoin, Ethereum, XRP e Solana).
        XCTAssertTrue(app.buttons["Tirar Bitcoin dos alertas"].waitForExistence(timeout: 5), "as moedas de sempre")
        shot("a2-ligado", app)

        app.buttons["alertas-adicionar"].tap()
        let tether = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Tether'")).firstMatch
        XCTAssertTrue(tether.waitForExistence(timeout: 20), "a lista do Mercado na folha")
        tether.tap()
        shot("a3-escolher", app)
        app.buttons["OK"].tap()
        XCTAssertTrue(app.buttons["Tirar Tether dos alertas"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Moedas, 5 moedas"].exists)
        shot("a4-lista", app)

        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.staticTexts["5 moedas"].waitForExistence(timeout: 5), "Ajustes mostra quantas moedas")
    }

    func testBellOnCoinPage() {
        let app = XCUIApplication()
        // A lista do Mercado vem das respostas gravadas (`-rede-gravada`): o limite do CoinGecko ao vivo derrubava este teste.
        let recorded = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/rede-gravada")
        app.launchArguments = ["-reset", "-demo", "-tela", "moeda", "-rede-gravada", recorded.path]
        app.launch()
        let bell = app.buttons["Avisar sobre o preço desta moeda"]
        XCTAssertTrue(bell.waitForExistence(timeout: 30), "a pagina do bitcoin abre pelo caminho do alerta, com o sino")
        bell.tap()
        allowNotificationsIfAsked()
        XCTAssertTrue(app.buttons["Desligar alertas desta moeda"].waitForExistence(timeout: 10))
        shot("a5-sino", app)
    }
}
