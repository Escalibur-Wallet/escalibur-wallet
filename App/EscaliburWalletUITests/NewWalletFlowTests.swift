import XCTest

/// Carteira nova: a escolha 12 | 24 palavras, a tela de seguranca antes das palavras
/// (criar e importar), a placa que se arrasta, voltar e confirmar depois, e observar
/// um endereco.
final class NewWalletFlowTests: XCTestCase {
    let pin = "111111"
    var shots: String? { ProcessInfo.processInfo.environment["ESCALIBUR_FOTOS"] }

    override func setUp() {
        continueAfterFailure = false
    }

    func shot(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let shots {
            try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(shots)/\(name).png"))
        }
    }

    func launch(_ screen: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-tela", screen]
        app.launch()
        return app
    }

    func type(pin: String, in app: XCUIApplication) {
        for digit in pin {
            let key = app.buttons.matching(identifier: "tecla-\(digit)").firstMatch
            XCTAssertTrue(key.waitForExistence(timeout: 10), "tecla \(digit)")
            key.tap()
        }
    }

    func text(_ prefix: String, in app: XCUIApplication, timeout: TimeInterval = 3) -> Bool {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch.waitForExistence(timeout: timeout)
    }

    /// Da tela de seguranca ate as palavras: a caixa desmarcada segura o botao.
    func acceptAndShowWords(_ app: XCUIApplication) {
        XCTAssertTrue(app.staticTexts["Só você tem a chave"].waitForExistence(timeout: 5))
        app.buttons["Marque o aceite para continuar"].tap()
        XCTAssertFalse(app.staticTexts["Confirme com o PIN"].waitForExistence(timeout: 1), "continuou sem o aceite")
        app.buttons["aceite-responsabilidade"].tap()
        app.buttons["Conferir o aparelho"].tap()
        // A carteira nova passa pela conferencia do aparelho antes das palavras.
        app.passDeviceCheck()
        XCTAssertTrue(app.staticTexts["Confirme com o PIN"].waitForExistence(timeout: 10))
        type(pin: pin, in: app)
    }

    /// O destaque roxo esta embaixo deste botao? Le o pixel da tela entre a borda e o
    /// texto, depois de a animacao assentar.
    func brightness(_ button: XCUIElement, in image: CGImage, app: XCUIApplication) -> Int {
        let scale = CGFloat(image.width) / app.windows.firstMatch.frame.width
        let point = CGPoint(x: (button.frame.minX + 10) * scale, y: button.frame.midY * scale)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: -point.x, y: point.y - CGFloat(image.height) + 1, width: CGFloat(image.width), height: CGFloat(image.height)))
        return Int(pixel[0]) + Int(pixel[1]) + Int(pixel[2])
    }

    /// O lado escolhido tem o segmento (vidro, mais claro que o trilho); o outro, so o
    /// trilho. Compara os dois lados na mesma imagem, sem depender da cor da selecao.
    func highlighted(_ button: XCUIElement, over other: XCUIElement, in app: XCUIApplication) -> Bool {
        usleep(600_000)
        guard let image = app.screenshot().image.cgImage else { return false }
        return brightness(button, in: image, app: app) > brightness(other, in: image, app: app) + 24
    }

    /// O bug do 12 | 24: tocar num lado tem de escolher esse lado, no destaque, no
    /// texto e na frase gerada. Confere tambem o estado de selecao que o VoiceOver le.
    func testWordCountFollowsTheTap() {
        let app = launch("criar")
        let twelve = app.buttons["12 palavras"]
        let twentyFour = app.buttons["24 palavras"]
        XCTAssertTrue(twentyFour.waitForExistence(timeout: 20))
        XCTAssertTrue(twelve.isSelected)
        XCTAssertFalse(twentyFour.isSelected)
        XCTAssertTrue(text("A senha da carteira são 12 palavras", in: app))

        XCTAssertTrue(highlighted(twelve, over: twentyFour, in: app), "destaque fora do 12 ao abrir")

        twentyFour.tap()
        XCTAssertTrue(twentyFour.isSelected, "tocou 24, a selecao ficou no 12")
        XCTAssertFalse(twelve.isSelected)
        XCTAssertTrue(text("A senha da carteira são 24 palavras", in: app), "tocou 24, o texto ficou em 12")
        XCTAssertTrue(highlighted(twentyFour, over: twelve, in: app), "tocou 24, o destaque ficou no 12")

        // Toque na ponta de dentro de cada lado, onde os dois encostam, e toques em
        // seguida, sem esperar a animacao.
        twelve.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        XCTAssertTrue(twelve.isSelected, "tocou a ponta do 12, foi para o 24")
        XCTAssertTrue(highlighted(twelve, over: twentyFour, in: app), "tocou a ponta do 12, o destaque foi para o 24")
        twentyFour.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)).tap()
        XCTAssertTrue(twentyFour.isSelected, "tocou a ponta do 24, foi para o 12")
        twelve.tap()
        twentyFour.tap()
        XCTAssertTrue(twentyFour.isSelected)
        XCTAssertTrue(highlighted(twentyFour, over: twelve, in: app), "toques seguidos, o destaque ficou no lado errado")

        app.buttons["Continuar"].tap()
        acceptAndShowWords(app)
        XCTAssertTrue(text("Palavras 1 a 3 de 24", in: app, timeout: 15), "escolheu 24, a frase nasceu com outro tamanho")
    }

    /// A placa se arrasta; da conferencia da para voltar; e da para sair e confirmar
    /// depois, com aviso, ficando o lembrete na Carteira.
    func testSwipeBackAndConfirmLater() {
        let app = launch("criar")
        XCTAssertTrue(app.buttons["Continuar"].waitForExistence(timeout: 20))
        app.buttons["Continuar"].tap()
        shot("seguranca-criar", app)
        acceptAndShowWords(app)

        XCTAssertTrue(text("Palavras 1 a 3 de 12", in: app, timeout: 15))
        let plate = app.staticTexts["palavra-2"]
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Esconde em'")).firstMatch.exists)
        // Arrasto de dedo, com a carta parada antes: o swipe do XCUITest e curto e rapido
        // demais, e caia na carta ainda assentando.
        drag(plate, by: -200)
        XCTAssertTrue(text("Palavras 4 a 6 de 12", in: app), "arrastar para a esquerda nao avancou")
        shot("placa-arrastavel", app)
        sleep(1)
        drag(app.staticTexts["palavra-5"], by: 200)
        XCTAssertTrue(text("Palavras 1 a 3 de 12", in: app), "arrastar para a direita nao voltou")

        for _ in 0..<3 { app.buttons["Próximas"].tap() }
        XCTAssertTrue(text("Palavras 10 a 12 de 12", in: app))
        app.buttons["Já anotei as 12"].tap()

        XCTAssertTrue(app.staticTexts["Confirme a senha da carteira"].waitForExistence(timeout: 5))
        app.buttons["Voltar"].tap()
        XCTAssertTrue(text("Palavras 1 a 3 de 12", in: app, timeout: 5), "voltar nao levou as palavras")
        for _ in 0..<3 { app.buttons["Próximas"].tap() }
        app.buttons["Já anotei as 12"].tap()

        XCTAssertTrue(app.buttons["Anotar e confirmar depois"].waitForExistence(timeout: 5))
        shot("confirmar-depois", app)
        app.buttons["Anotar e confirmar depois"].tap()
        XCTAssertTrue(app.alerts["Confirmar depois?"].waitForExistence(timeout: 5))
        app.alerts.buttons["Confirmar depois"].tap()

        XCTAssertTrue(app.staticTexts["Falta confirmar que você anotou as palavras"].waitForExistence(timeout: 10))
    }

    /// Escolher as palavras (pedido do dono, 17/10/2026): as 11 primeiras digitadas, a 12a
    /// sorteada pelo app, mostrada grande, e a mesma na placa das palavras.
    func testChooseOwnWords() {
        let app = launch("criar")
        let own = app.buttons["escolher-palavras"]
        XCTAssertTrue(own.waitForExistence(timeout: 20))
        own.tap()
        XCTAssertTrue(app.staticTexts["Só você tem a chave"].waitForExistence(timeout: 5))
        app.buttons["aceite-responsabilidade"].tap()
        app.buttons["Conferir o aparelho"].tap()
        // O anel conferido, com o fundo de pixels em aneis respirando.
        if app.staticTexts["Aparelho conferido"].waitForExistence(timeout: 30) {
            sleep(2)
            shot("e0b-conferido", app)
        }
        app.passDeviceCheck()

        if !app.staticTexts["Escolha as suas palavras"].waitForExistence(timeout: 10) { shot("e0-sem-escolher", app) }
        XCTAssertTrue(app.staticTexts["Escolha as suas palavras"].exists)
        XCTAssertFalse(app.buttons["Importar"].exists)
        let first = app.otherElements["palavra-1"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertFalse(app.otherElements["palavra-12"].exists, "a 12a e do app, nao do dono")
        XCTAssertTrue(app.descendants(matching: .any)["palavra-sorteada"].exists, "a 12a nao aparece travada")
        // O porque do aviso fica recolhido, e abre num toque.
        XCTAssertFalse(text("Pessoas tendem a escolher palavras", in: app, timeout: 1))
        let caution = app.buttons["aviso-escolhidas"]
        caution.tap()
        XCTAssertTrue(text("Pessoas tendem a escolher palavras", in: app))
        shot("e1-aviso-aberto", app)
        caution.tap()
        shot("e1-escolher", app)
        first.tap()
        // Palavra inteira e o toque na sugestao, como uma pessoa: o typeText rapido do
        // simulador as vezes pula uma letra no meio da palavra.
        for word in ["zoo", "vocal", "tiger", "ocean", "march", "liquid", "hotel", "frog"] {
            for letter in word {
                app.typeText(String(letter))
                usleep(120_000)
            }
            let suggestion = app.buttons[word]
            XCTAssertTrue(suggestion.waitForExistence(timeout: 5), "sem a sugestao \(word)")
            suggestion.tap()
        }
        // As tres ultimas pela lista de palavras, pela letra.
        app.tapWhenEnabled(app.buttons["escolher-na-lista"])
        XCTAssertTrue(app.staticTexts["lista-progresso"].waitForExistence(timeout: 5))
        XCTAssertTrue(text("Toque numa palavra para preencher a 9ª de 11", in: app))
        shot("e1d-lista", app)
        for (letter, word) in [("d", "dad"), ("b", "bacon"), ("a", "acid")] {
            app.buttons["letra-\(letter)"].tap()
            let button = app.buttons[word].firstMatch
            if !button.waitForExistence(timeout: 5) { shot("e1e-sem-\(word)", app) }
            XCTAssertTrue(button.exists, "sem \(word) na lista")
            usleep(400_000)
            button.tap()
            // A palavra tocada fica em verde, com o numero da posicao; tocar de novo desmarca
            // e a posicao volta a ser a da vez (pedido do dono, 18/10/2026).
            if word == "dad" {
                XCTAssertTrue(text("Toque numa palavra para preencher a 10ª de 11", in: app))
                XCTAssertEqual(button.value as? String, "escolhida, toque para tirar")
                shot("e1f-verde", app)
                button.tap()
                XCTAssertTrue(text("Toque numa palavra para preencher a 9ª de 11", in: app), "tocar de novo nao desmarcou")
                XCTAssertNotEqual(button.value as? String, "escolhida, toque para tirar")
                usleep(400_000)
                button.tap()
                XCTAssertTrue(text("Toque numa palavra para preencher a 10ª de 11", in: app))
            }
        }
        // Com as 11 preenchidas, a lista fecha sozinha.
        XCTAssertTrue(app.staticTexts["lista-progresso"].waitForNonExistence(timeout: 5), "a lista nao fechou")
        let draw = app.buttons["sortear-ultima"]
        if !draw.waitForExistence(timeout: 5) { shot("e1a-sem-sortear", app) }
        XCTAssertTrue(draw.exists)
        app.buttons["Mostrar palavras"].tap()
        shot("e1b-digitadas", app)
        app.tapWhenEnabled(draw)
        if !app.staticTexts["Confirme com o PIN"].waitForExistence(timeout: 10) { shot("e1c-sem-pin", app) }
        XCTAssertTrue(app.staticTexts["Confirme com o PIN"].exists)
        type(pin: pin, in: app)

        let last = app.staticTexts["ultima-palavra"]
        XCTAssertTrue(last.waitForExistence(timeout: 15), "a 12a nao apareceu")
        let drawn = last.label
        XCTAssertFalse(drawn.isEmpty)
        XCTAssertTrue(text("A 12ª palavra", in: app))
        shot("e2-sorteada", app)
        app.buttons["anotei-ultima"].tap()

        XCTAssertTrue(text("Palavras 1 a 3 de 12", in: app, timeout: 15))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'zoo'")).firstMatch.exists, "a 1a nao e a escolhida")
        for _ in 0..<3 { app.buttons["Próximas"].tap() }
        XCTAssertTrue(text("Palavras 10 a 12 de 12", in: app))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", drawn)).firstMatch.exists, "a placa nao mostra a sorteada")
        shot("e3-placa", app)
    }

    /// Toca uma linha da folha "Adicionar carteira" e espera a tela empurrada. O demo ainda
    /// monta a Carteira por baixo nos primeiros segundos; empurrar uma tela antes disso a
    /// perde quando a cobertura e refeita, e a folha fica parada na lista. Com a maquina
    /// carregada a espera nao basta: se a tela nao veio e a linha continua la, toca de novo
    /// (ate 3 toques).
    private func openFromAddSheet(_ row: XCUIElement, expecting title: XCUIElement) {
        sleep(4)
        for _ in 0..<3 {
            row.tap()
            if title.waitForExistence(timeout: 5) || !row.exists { return }
        }
    }

    /// Arrasta o elemento na horizontal, como um dedo.
    private func drag(_ element: XCUIElement, by dx: CGFloat) {
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: dx, dy: 0)), withVelocity: 600, thenHoldForDuration: 0)
    }

    /// Importar passa pela tela de seguranca; o link abre os Termos.
    func testImportShowsResponsibilityFirst() {
        let app = launch("adicionar")
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Importar com a senha da carteira'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        openFromAddSheet(row, expecting: app.staticTexts["Só você tem a chave"])

        XCTAssertTrue(app.staticTexts["Só você tem a chave"].waitForExistence(timeout: 5))
        shot("seguranca-importar", app)
        app.buttons["Marque o aceite para continuar"].tap()
        sleep(1)
        XCTAssertTrue(app.staticTexts["Só você tem a chave"].exists, "continuou sem o aceite")

        app.descendants(matching: .any)["link-termos"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["A sua responsabilidade"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Só você guarda a senha da carteira'")).firstMatch.exists
                      || app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Só você guarda a senha da carteira'")).firstMatch.exists)
        app.buttons["Fechar"].tap()

        app.buttons["aceite-responsabilidade"].tap()
        XCTAssertTrue(app.buttons["aceite-responsabilidade"].isSelected)
        app.tapWhenEnabled(app.buttons["Conferir o aparelho"])
        app.passDeviceCheck()
        XCTAssertTrue(app.staticTexts["Importar com a senha da carteira"].waitForExistence(timeout: 5))
    }

    /// Revelar a senha: o titulo diz "suas palavras" e a lista continua "Estou ciente que:".
    func testRevealWarningReadsAsOneSentence() {
        let app = launch("revelar")
        XCTAssertTrue(app.staticTexts["Ninguém da Escalibur vai pedir suas palavras"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Estou ciente que:"].exists)
        XCTAssertTrue(app.buttons["Quem tem as palavras tem o saldo"].exists || app.staticTexts["Quem tem as palavras tem o saldo"].exists)
        shot("revelar-ciente", app)
    }

    /// Observar: colar ou digitar, a rede aparece com o logo, o botao libera.
    func testWatchAddress() {
        let app = launch("observar")
        XCTAssertTrue(app.staticTexts["Observar um endereço"].waitForExistence(timeout: 20))
        shot("observar-vazio", app)
        let input = app.descendants(matching: .any).matching(identifier: "campo-endereco").firstMatch
        XCTAssertTrue(input.exists)
        input.tap()
        input.typeText("0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed")
        XCTAssertTrue(app.staticTexts["Endereço EVM"].waitForExistence(timeout: 5))
        app.scrollViews.firstMatch.swipeDown()
        XCTAssertTrue(app.buttons["Observar"].isEnabled)
        shot("observar-evm", app)
    }
}

/// A placa das palavras: o cartao vira para as proximas, e "Ver todas de uma vez" mostra
/// as 12 numa placa so (pedido do dono, 15/10/2026). A frase e sorteada na hora pela tela
/// de teste e descartada.
final class RecordWordsDeckTests: XCTestCase {
    func testNextFlipsAndShowAll() {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-tela", "palavras"]
        app.launch()
        XCTAssertTrue(app.staticTexts["palavra-1"].waitForExistence(timeout: 30))
        app.buttons["Próximas"].tap()
        XCTAssertTrue(app.staticTexts["palavra-4"].waitForExistence(timeout: 5))
        app.buttons["ver-todas-palavras"].tap()
        XCTAssertTrue(app.staticTexts["palavra-12"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["palavra-1"].exists)
        XCTAssertTrue(app.buttons["Já anotei as 12"].exists)
        shot("palavras-todas", app)
    }

    /// Copiar as palavras so depois do aviso: os tres "estou ciente" liberam o botao, e a
    /// copia avisa que some em 1 minuto (pedido do dono, 15/10/2026).
    func testCopyNeedsAllAcknowledgements() {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-tela", "palavras"]
        app.launch()
        XCTAssertTrue(app.staticTexts["palavra-1"].waitForExistence(timeout: 30))
        app.buttons["ver-todas-palavras"].tap()
        let copy = app.buttons["copiar-palavras"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        copy.tap()
        let confirm = app.buttons["confirmar-copia"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertFalse(confirm.isEnabled)
        app.buttons["ciente-copia-0"].tap()
        app.buttons["ciente-copia-1"].tap()
        XCTAssertFalse(confirm.isEnabled)
        app.buttons["ciente-copia-2"].tap()
        shot("copiar-aviso", app)
        XCTAssertTrue(confirm.isEnabled)
        confirm.tap()
        XCTAssertTrue(app.staticTexts["Palavras copiadas. Elas somem em 1 minuto."].waitForExistence(timeout: 5))
        shot("copiar-feito", app)
    }

    private func shot(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let shots = ProcessInfo.processInfo.environment["ESCALIBUR_FOTOS"] {
            try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(shots)/\(name).png"))
        }
    }
}
