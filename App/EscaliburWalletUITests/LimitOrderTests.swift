import XCTest

/// Ordem limite: os prazos que a CoW aceita, o teclado do preco-alvo e a folha de ordens
/// abertas, lida da rede.
final class LimitOrderTests: XCTestCase {
    var shots: String? { ProcessInfo.processInfo.environment["ESCALIBUR_FOTOS"] }

    override func setUp() {
        continueAfterFailure = false
    }

    func shot(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let shots { try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(shots)/\(name).png")) }
    }

    func testValiditiesKeyboardAndOpenOrders() {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-tela", "trocar"]
        app.launch()
        let limit = app.buttons["Limite"]
        XCTAssertTrue(limit.waitForExistence(timeout: 30))
        limit.tap()

        // O preco-alvo: "Pronto" fecha o teclado deste campo tambem.
        let price = app.textFields.element(boundBy: 1)
        XCTAssertTrue(price.waitForExistence(timeout: 10))
        price.tap()
        price.typeText("3000")
        let done = app.buttons["Pronto"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()
        let until = Date().addingTimeInterval(5)
        while Date() < until, app.keyboards.count > 0 { usleep(200_000) }
        XCTAssertEqual(app.keyboards.count, 0, "o teclado do preco-alvo nao fechou")

        // Na CoW: so os prazos que o protocolo aceita, sem "Ate cancelar".
        app.swipeUp()
        XCTAssertTrue(app.buttons["30 dias"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["7 dias"].exists && app.buttons["1 dia"].exists)
        XCTAssertFalse(app.buttons["Até cancelar"].exists)
        shot("l1-prazos", app)
        app.swipeUp()
        // Com ordens, o titulo traz quantas: "Ordens abertas (2)".
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Ordens abertas'")).firstMatch.waitForExistence(timeout: 5))
        let empty = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Nenhuma ordem aberta'")).firstMatch
        let retry = app.buttons["Tentar de novo"]
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Vende'")).firstMatch
        let deadline = Date().addingTimeInterval(40)
        while Date() < deadline, !(empty.exists || retry.exists || row.exists) { usleep(500_000) }
        shot("l2-ordens-abertas", app)
        XCTAssertTrue(empty.exists || retry.exists || row.exists, "a folha nao terminou de ler")
    }

    /// "Criar também na 1inch" e "Criar também na CoW" (pedido do dono, 14/12/2026), com as ordens de exemplo da Base
    /// (`-tela ordens-gemea`, sem rede): a ordem só na CoW oferece a 1inch, a só na 1inch oferece a CoW (a CoW negocia o
    /// par), o par nas duas não oferece nada, e tocar abre a revisão de sempre com o aceite das duas ordens.
    func testTwinOfferOnOpenOrderSheet() {
        let app = XCUIApplication()
        // `-sem-outra-chave`: a carteira de teste conta como limpa (o contrato EIP-7702 que outros instalaram nela fecharia a
        // revisao com o aviso dele, e nao e o que este teste confere).
        app.launchArguments = ["-reset", "-demo", "-sem-outra-chave", "-tela", "ordens-gemea"]
        app.launch()
        XCTAssertTrue(app.buttons["Limite"].waitForExistence(timeout: 30))

        func open(_ prefix: String) {
            let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
            var tries = 0
            while tries < 8, !(row.exists && row.isHittable) {
                app.swipeUp()
                tries += 1
            }
            XCTAssertTrue(row.waitForExistence(timeout: 10), "sem a linha \(prefix)")
            row.tap()
            XCTAssertTrue(app.buttons["ordem-cancelar"].waitForExistence(timeout: 10), "a folha da ordem nao abriu")
        }
        func close() {
            app.buttons["Fechar"].firstMatch.tap()
            XCTAssertTrue(app.buttons["ordem-cancelar"].waitForNonExistence(timeout: 5), "a folha nao fechou")
        }
        let twin = app.buttons["ordem-criar-gemea"]

        // A ordem só na CoW: "Criar também na 1inch".
        open("Vende 250")
        _ = twin.waitForExistence(timeout: 5)
        sleep(1)
        shot("detalhes-cow-depois", app)
        XCTAssertTrue(twin.exists, "a ordem so da CoW nao oferece a gemea")
        XCTAssertEqual(twin.label, "Criar também na 1inch")
        close()

        // A ordem só na 1inch: "Criar também na CoW", depois da resposta da CoW sobre o par.
        open("Vende 100")
        XCTAssertTrue(twin.waitForExistence(timeout: 10), "a ordem so da 1inch nao oferece a gemea")
        XCTAssertEqual(twin.label, "Criar também na CoW")
        sleep(1)
        shot("detalhes-1inch-depois", app)
        close()

        // O par nas duas: sem o botão.
        open("Vende 40")
        XCTAssertTrue(app.descendants(matching: .any)["ordem-nota-duas"].waitForExistence(timeout: 5), "a linha nao e o par")
        sleep(2)
        XCTAssertFalse(twin.exists, "o par oferece a gemea")
        shot("detalhes-par", app)
        close()

        // Tocar abre a revisão normal da ordem limite, com o aceite das duas ordens.
        open("Vende 250")
        XCTAssertTrue(twin.waitForExistence(timeout: 5))
        twin.tap()
        let acknowledgement = app.descendants(matching: .any)["aceite-ordem-nas-duas"]
        XCTAssertTrue(acknowledgement.waitForExistence(timeout: 30), "a revisao da gemea nao trouxe o aceite")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Ordem limite na 1inch: vender 250'")).firstMatch.exists,
                      "a revisao nao e a da ordem na 1inch")
        sleep(1)
        shot("revisao-gemea-topo", app)
        var tries = 0
        while tries < 6, !acknowledgement.isHittable {
            app.swipeUp()
            tries += 1
        }
        sleep(1)
        shot("revisao-gemea", app)
    }

    /// A lista de redes da troca mostra o logo de cada uma, e escolher troca a rede.
    func testNetworkPickerLists() {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-tela", "trocar"]
        app.launch()
        let menu = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Rede:'")).firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 30))
        menu.tap()
        let solana = app.buttons["Solana"].firstMatch
        XCTAssertTrue(solana.waitForExistence(timeout: 5))
        shot("l3-redes", app)
        solana.tap()
        XCTAssertTrue(app.buttons["Rede: Solana"].waitForExistence(timeout: 5))
    }

    /// Editar uma ordem aberta: a tela propria de editar abre com os valores dela, sem a
    /// aba de troca em volta, e fechar volta para a troca.
    func testEditOpenOrderPrefillsTheForm() {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-tela", "editar-ordem"]
        app.launch()
        let banner = app.descendants(matching: .any)["editando-ordem"]
        XCTAssertTrue(banner.waitForExistence(timeout: 30), "a tela de editar nao abriu")
        XCTAssertTrue(app.staticTexts["Editar ordem"].exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Ordem de 0,5'")).firstMatch.exists)
        // A carteira da demo nao tem ETH: o rodape oferece receber, no lugar de revisar.
        XCTAssertTrue(app.buttons["Revisar a mudança"].exists || app.buttons["Receber ETH"].exists)
        // Os campos da tela de editar, e nao os da troca por baixo dela: a aba de troca segue montada no modo limite, com o
        // proprio "limite-preco" vazio. A rolagem da edicao e a que tem o cabecalho "editando-ordem".
        let edit = app.scrollViews.containing(.any, identifier: "editando-ordem").firstMatch
        XCTAssertTrue(edit.exists, "sem a rolagem da tela de editar")
        XCTAssertTrue(edit.textFields.matching(NSPredicate(format: "value == '0,5' OR value == '0.5'")).firstMatch.exists, "o valor nao veio da ordem")
        // O campo do preco mostra o milhar da regiao, como o do valor (`TradeAmountInput.shown`): "3.000" em portugues.
        let price = edit.textFields["limite-preco"]
        XCTAssertTrue(price.exists, "sem o campo do preco")
        XCTAssertTrue(["3.000", "3000"].contains(price.value as? String ?? ""), "o preco nao veio da ordem")
        // A troca continua por baixo da edicao, com o prazo dela (30 dias): o "7 dias" escolhido
        // e o da edicao.
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == '7 dias' AND selected == true")).firstMatch.exists,
                      "o prazo nao e o mais perto do que restava")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "l9-editar"
        attachment.lifetime = .keepAlways
        add(attachment)
        app.buttons["Fechar"].firstMatch.tap()
        XCTAssertTrue(banner.waitForNonExistence(timeout: 3), "fechar nao saiu da edicao")
        XCTAssertTrue(app.buttons["Limite"].waitForExistence(timeout: 3), "fechar nao voltou para a troca")
    }
}

