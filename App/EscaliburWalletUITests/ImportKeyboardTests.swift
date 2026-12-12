import UIKit
import XCTest

/// A tela de importar com o teclado proprio e com o Colar em vidro: o iOS so cola pelo
/// PasteButton se ele estiver visivel e legivel, e a capsula dele agora e transparente,
/// com o vidro por tras. Aqui o toque tem de colar de verdade.
final class ImportKeyboardTests: XCTestCase {
    var shots: String? { ProcessInfo.processInfo.environment["ESCALIBUR_FOTOS"] }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func shot(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let shots { try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(shots)/\(name).png")) }
    }

    /// O Colar do sistema (`PasteButton`) so cola depois de o iOS desenha-lo: na rodada completa de 09/12/2026 o toque chegou
    /// com o botao ja na arvore de acessibilidade mas a capsula ainda vazia (a captura `k0-colar`), o iOS ignorou o toque, e a
    /// frase nao entrou. Toca de novo, ate tres vezes, so enquanto a primeira palavra continua vazia; o que se confere segue
    /// sendo a frase colada pelo botao do sistema (o app limpa a area de transferencia ao colar: um segundo toque depois de
    /// colar nao cola nada).
    private func tapSystemPasteUntilFilled(_ paste: XCUIElement, _ app: XCUIApplication) -> XCTWaiter.Result {
        let first = app.otherElements["palavra-1"]
        var result = XCTWaiter.Result.timedOut
        for _ in 0..<3 {
            paste.tap()
            let filled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Palavra 1, preenchida'"), object: first)
            result = XCTWaiter.wait(for: [filled], timeout: 5)
            if result == .completed { break }
        }
        return result
    }

    func testPasteButtonFills() {
        // A frase publica de teste do BIP-39, nunca uma carteira de verdade.
        UIPasteboard.general.string = Array(repeating: "abandon", count: 11).joined(separator: " ") + " about"
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-tela", "frase", "-frase-topo"]
        app.launch()
        let paste = app.buttons.matching(NSPredicate(format: "label == 'Colar' OR label == 'Paste'")).firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 30))
        shot("k0-colar", app)
        XCTAssertEqual(tapSystemPasteUntilFilled(paste, app), .completed, "o Colar em vidro nao colou")
        XCTAssertEqual(app.otherElements["palavra-12"].label, "Palavra 12, preenchida")
    }

    /// Quando o iOS encolhe o Colar do sistema, o do app entra no lugar (`AppPasteButton`): o
    /// iOS pergunta antes de colar, e a frase entra igual.
    func testAppPasteButtonFills() {
        UIPasteboard.general.string = Array(repeating: "abandon", count: 11).joined(separator: " ") + " about"
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-tela", "frase", "-frase-topo", "-colar-do-app"]
        app.launch()
        let paste = app.buttons.matching(NSPredicate(format: "label == 'Colar' OR label == 'Paste'")).firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 30))
        shot("k0-colar-do-app", app)
        paste.tap()
        // O pedido do iOS vem do sistema, por cima do app (que fica coberto pela capa lima).
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons
            .matching(NSPredicate(format: "label == 'Allow Paste' OR label == 'Permitir Colar'")).firstMatch
        XCTAssertTrue(allow.waitForExistence(timeout: 10), "o iOS nao perguntou antes de colar")
        allow.tap()
        let first = app.otherElements["palavra-1"]
        let filled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Palavra 1, preenchida'"), object: first)
        XCTAssertEqual(XCTWaiter.wait(for: [filled], timeout: 10), .completed, "o Colar do app nao colou")
        XCTAssertEqual(app.otherElements["palavra-12"].label, "Palavra 12, preenchida")
    }

    /// O Colar de observar um endereco (relato do dono, 01/11/2026: nao colava), com o botao do
    /// sistema e com o do app.
    func testWatchAddressPasteFills() {
        for appButton in [true, false] {
            let address = "0x4B1c0000000000000000000000000000000007e09"
            UIPasteboard.general.string = address
            let app = XCUIApplication()
            app.launchArguments = ["-reset", "-demo", "-tela", "observar"] + (appButton ? ["-colar-do-app"] : [])
            app.launch()
            let paste = app.buttons.matching(NSPredicate(format: "label == 'Colar' OR label == 'Paste'")).firstMatch
            XCTAssertTrue(paste.waitForExistence(timeout: 30))
            shot(appButton ? "w1-colar-do-app" : "w1-colar", app)
            paste.tap()
            if appButton {
                let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons
                    .matching(NSPredicate(format: "label == 'Allow Paste' OR label == 'Permitir Colar'")).firstMatch
                if allow.waitForExistence(timeout: 5) { allow.tap() }
            }
            let field = app.textFields["campo-endereco"].exists ? app.textFields["campo-endereco"] : app.textViews["campo-endereco"]
            let filled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", address), object: field)
            XCTAssertEqual(XCTWaiter.wait(for: [filled], timeout: 10), .completed,
                           "o Colar de observar endereco nao colou (botao do app: \(appButton)); campo: \(String(describing: field.value)), existe: \(field.exists), botao: \(paste.frame)")
            shot(appButton ? "w2-colado-do-app" : "w2-colado", app)
            app.terminate()
        }
    }

    /// A frase numerada, como outras carteiras e o Notas mostram (pedido do dono, 30/10/2026):
    /// os numeros nao viram palavras, e o aviso de colado nao fala em sincronizar.
    func testNumberedPasteFills() {
        let words = Array(repeating: "abandon", count: 11) + ["about"]
        UIPasteboard.general.string = words.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-tela", "frase", "-frase-topo"]
        app.launch()
        let paste = app.buttons.matching(NSPredicate(format: "label == 'Colar' OR label == 'Paste'")).firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 30))
        XCTAssertEqual(tapSystemPasteUntilFilled(paste, app), .completed, "a frase numerada nao colou")
        XCTAssertEqual(app.otherElements["palavra-12"].label, "Palavra 12, preenchida")
        XCTAssertTrue(app.staticTexts["Colado. A área de transferência foi limpa agora."].exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'sincroniz'")).firstMatch.exists)
        shot("k0-colar-numerada", app)
    }

    func testOwnKeyboardTypesOnlyListWords() {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-tela", "frase", "-frase-topo", "-teclado-proprio"]
        app.launch()
        let first = app.otherElements["palavra-1"]
        XCTAssertTrue(first.waitForExistence(timeout: 30))
        first.tap()
        let a = app.buttons["teclado-a"]
        XCTAssertTrue(a.waitForExistence(timeout: 10), "o teclado proprio nao subiu")
        // O teclado do iPhone nao sobe.
        XCTAssertEqual(app.keyboards.count, 0, "o teclado do iPhone subiu junto")
        for letter in "aban" { app.buttons["teclado-\(letter)"].tap() }
        // Depois de "aban", nenhuma palavra da lista segue com "x".
        XCTAssertFalse(app.buttons["teclado-x"].isEnabled, "uma letra fora da lista ficou acesa")
        shot("k1-teclado", app)
        app.buttons["teclado-seguinte"].tap()
        let typed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Palavra 1, preenchida'"), object: first)
        XCTAssertEqual(XCTWaiter.wait(for: [typed], timeout: 5), .completed, "o Seguinte nao fechou a palavra")
        // O globo devolve o teclado do iPhone, para as frases que este nao escreve, depois
        // de perguntar.
        app.buttons["teclado-sistema"].tap()
        let confirm = app.alerts.buttons["Usar o do iPhone"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "o globo nao perguntou")
        confirm.tap()
        app.otherElements["palavra-2"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "o globo nao trouxe o teclado do iPhone")
    }

    /// Tocar numa posicao ja preenchida abre a palavra para corrigir (visto no app de verdade,
    /// 16/10/2026). Aberta, a posicao diz "editando".
    func testTapPreviousSlotToEdit() {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-tela", "frase", "-frase-topo", "-teclado-proprio"]
        app.launch()
        let first = app.otherElements["palavra-1"]
        XCTAssertTrue(first.waitForExistence(timeout: 30))
        first.tap()
        XCTAssertTrue(app.buttons["teclado-a"].waitForExistence(timeout: 10))
        for letter in "aban" { app.buttons["teclado-\(letter)"].tap() }
        app.buttons["teclado-seguinte"].tap()
        for letter in "abil" { app.buttons["teclado-\(letter)"].tap() }
        app.buttons["teclado-seguinte"].tap()
        let second = app.otherElements["palavra-2"]
        let filled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Palavra 2, preenchida'"), object: second)
        XCTAssertEqual(XCTWaiter.wait(for: [filled], timeout: 5), .completed)
        first.tap()
        let editing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'editando'"), object: first)
        let opened = XCTWaiter.wait(for: [editing], timeout: 5)
        shot("k4-corrigir", app)
        XCTAssertEqual(opened, .completed, "tocar na posicao anterior nao abriu a palavra para corrigir")
    }

    func testWordCountPickerAndKeyboardInfo() {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-tela", "frase", "-frase-topo", "-teclado-proprio"]
        app.launch()
        // 12 e 24 a vista; o "+" abre os outros, e escolhido um, voltam dois.
        XCTAssertTrue(app.buttons["12 palavras"].waitForExistence(timeout: 30))
        XCTAssertTrue(app.buttons["24 palavras"].exists)
        XCTAssertFalse(app.buttons["18"].exists)
        shot("k2-tamanhos", app)
        app.buttons["palavras-mais"].tap()
        XCTAssertTrue(app.buttons["18"].waitForExistence(timeout: 3))
        app.buttons["18"].tap()
        XCTAssertTrue(app.buttons["18 palavras"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["24 palavras"].exists)
        XCTAssertFalse(app.buttons["12 palavras"].exists)
        XCTAssertTrue(app.otherElements["palavra-18"].exists)

        // O nome do teclado abre a explicacao, e dela se desliga o teclado proprio.
        app.otherElements["palavra-1"].tap()
        let about = app.buttons["teclado-sobre"]
        XCTAssertTrue(about.waitForExistence(timeout: 10))
        about.tap()
        let disable = app.buttons["teclado-desativar"]
        XCTAssertTrue(disable.waitForExistence(timeout: 5))
        sleep(2)
        shot("k3-sobre-teclado", app)
    }

    /// A palavra fechada continua na posicao dela (cifrada) quando a seguinte comeca: o dono
    /// relatou que ela sumia (16/10/2026).
    func testPreviousWordStaysWhileTypingNext() {
        for own in [false, true] {
            let app = XCUIApplication()
            app.launchArguments = ["-reset", "-demo", "-tela", "frase", "-frase-topo"] + (own ? ["-teclado-proprio"] : [])
            app.launch()
            let first = app.otherElements["palavra-1"]
            XCTAssertTrue(first.waitForExistence(timeout: 30))
            first.tap()
            if own {
                app.typeOnOwnKeyboard("abandon")
                for letter in "abi" { app.buttons["teclado-\(letter)"].tap() }
            } else {
                app.typeText("abandon ")
                app.typeText("abi")
            }
            sleep(1)
            shot(own ? "k4-proxima-proprio" : "k4-proxima-iphone", app)
            XCTAssertEqual(first.label, "Palavra 1, preenchida", "a palavra 1 sumiu ao digitar a 2")
            app.terminate()
        }
    }
}
