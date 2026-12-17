import XCTest

/// "Todas as carteiras" (17/12/2026): a aba Trocar e o botao Trocar ficam onde estao, apagados, e o toque diz por que. A
/// troca le e assina uma carteira so.
final class AllWalletsSwapTests: XCTestCase {
    var shots: String? { ProcessInfo.processInfo.environment["ESCALIBUR_FOTOS"] }

    func shot(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let shots { try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(shots)/\(name).png")) }
    }

    func testSwapTabStaysPutAndSaysWhy() {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-tela", "todas"]
        app.launch()
        let total = app.staticTexts["todas-titulo-total"]
        XCTAssertTrue(total.waitForExistence(timeout: 30), "a soma de todas as carteiras deveria abrir")

        let reason = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Trocar funciona em uma carteira por vez'")).firstMatch
        // O botao Trocar da Carteira, apagado, diz por que nao abre.
        app.buttons["todas-trocar"].tap()
        XCTAssertTrue(reason.waitForExistence(timeout: 5), "o botao Trocar deveria dizer por que nao abre")
        XCTAssertTrue(total.exists)
        XCTAssertTrue(reason.waitForNonExistence(timeout: 10))

        // A aba Trocar fica onde esta e diz o mesmo. Vem depois do botao: o aviso aparece na tela nos dois casos (gravacao
        // da c-185), mas a janela do primeiro aviso da sessao, criada no toque da aba, nao entra na arvore que o XCTest le.
        app.tabBars.buttons["Trocar"].tap()
        XCTAssertTrue(reason.waitForExistence(timeout: 5), "a aba Trocar deveria dizer por que nao abre")
        XCTAssertTrue(app.tabBars.buttons["Carteira"].isSelected, "a aba Carteira deveria continuar escolhida")
        XCTAssertFalse(app.tabBars.buttons["Trocar"].isSelected, "a aba Trocar nao deveria abrir")
        shot("todas-aba-trocar", app)
    }
}
