import XCTest

/// Receber: moeda, depois rede, depois endereco.
final class ReceiveFlowTests: XCTestCase {
    var shots: String? { ProcessInfo.processInfo.environment["ESCALIBUR_FOTOS"] }

    func shot(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let shots { try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(shots)/\(name).png")) }
    }

    /// Com `-sem-outra-chave`: a Tron da carteira de teste tem outro dono na rede de verdade (`SecurityFlowHelpers`).
    func testCoinThenNetworkThenAddress() {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-sem-outra-chave"]
        app.launch()
        let receive = app.buttons["Receber"].firstMatch
        XCTAssertTrue(receive.waitForExistence(timeout: 30))
        receive.tap()
        let usdt = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'USDT'")).firstMatch
        XCTAssertTrue(usdt.waitForExistence(timeout: 10))
        shot("r1-moedas", app)
        usdt.tap()
        let tron = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Tron'")).firstMatch
        XCTAssertTrue(tron.waitForExistence(timeout: 10))
        shot("r2-redes", app)
        tron.tap()
        let title = app.staticTexts["Receber USDT"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        // O contrato do token no cartao dele, com o copiar so no icone; o botao do topo saiu
        // (pedido do dono, 17/10/2026).
        let contract = app.buttons["receber-copiar-contrato"]
        for _ in 0..<3 where !contract.isHittable { app.swipeUp() }
        XCTAssertTrue(contract.waitForExistence(timeout: 5), "sem o copiar do contrato")
        XCTAssertGreaterThan(contract.frame.minY, title.frame.maxY, "o contrato deveria ficar no cartao, abaixo do titulo")
        shot("r3-endereco", app)
        contract.tap()
        XCTAssertTrue(app.staticTexts["Contrato do token copiado."].waitForExistence(timeout: 5), "copiar o contrato nao avisou")

        // Copiar mostra que copiou: no botao e no aviso, por cima da folha de Receber.
        // O da folha, nao o "Copiar endereço" do topo da Carteira, que fica por baixo.
        app.buttons.matching(NSPredicate(format: "label == 'Copiar endereço' AND identifier != 'copiar-endereco-carteira'")).firstMatch.tap()
        XCTAssertTrue(app.buttons["Endereço copiado"].waitForExistence(timeout: 3), "o botao deveria dizer que copiou")
        let toast = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Endereço copiado.'")).firstMatch
        XCTAssertTrue(toast.waitForExistence(timeout: 5), "o aviso de copiado deveria aparecer por cima da folha")
        shot("r4-copiado", app)
    }

    /// Token emitido (RLUSD no XRP Ledger): a tela avisa da linha de confianca. Com `-sem-outra-chave`: o XRP Ledger da
    /// carteira de teste tem outra chave no controle na rede de verdade (`SecurityFlowHelpers`). A conta dela nao tem linha
    /// de confianca do RLUSD (conferido em 09/12/2026), e por isso o aviso aparece.
    func testIssuedTokenTrustLineNote() {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-sem-outra-chave"]
        app.launch()
        let receive = app.buttons["Receber"].firstMatch
        XCTAssertTrue(receive.waitForExistence(timeout: 30))
        receive.tap()
        let rlusd = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'RLUSD'")).firstMatch
        // A lista tem as nativas e depois dezenas de tokens: rola ate o RLUSD aparecer.
        for _ in 0..<6 where !rlusd.waitForExistence(timeout: 2) { app.swipeUp() }
        XCTAssertTrue(rlusd.waitForExistence(timeout: 10))
        rlusd.tap()
        let xrpl = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'XRP Ledger'")).firstMatch
        if xrpl.waitForExistence(timeout: 5) { xrpl.tap() }
        XCTAssertTrue(app.staticTexts["Receber RLUSD"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["pela rede XRP Ledger"].waitForExistence(timeout: 15), "o endereco do XRP Ledger nao apareceu")
        app.swipeUp()
        let note = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Para receber RLUSD, esta conta precisa antes de uma linha de confiança'")).firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 5), "sem o aviso da linha de confianca")
        shot("r4-rlusd-linha", app)
    }

    /// Ao lado do olho, na Carteira: copiar o endereco numa tela com cada rede e o icone dela.
    func testCopyAddressFromWalletHeader() {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo"]
        app.launch()
        // O copiar fica na lista de carteiras, que abre no nome da carteira.
        let name = app.buttons["carteira-nome"]
        XCTAssertTrue(name.waitForExistence(timeout: 30))
        name.tap()
        let copy = app.buttons["copiar-endereco-carteira"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5), "sem o copiar na lista de carteiras")
        shot("r6-lista-carteiras", app)
        copy.tap()
        XCTAssertTrue(app.staticTexts["Copiar endereço"].waitForExistence(timeout: 5), "a tela de copiar nao abriu")
        let evm = app.buttons["copiar-ethereum"]
        XCTAssertTrue(evm.waitForExistence(timeout: 5), "sem a linha das redes EVM")
        // Tocar na linha das EVM (fora do copiar) abre as redes, sem copiar nem fechar.
        app.buttons["redes-evm"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["rede-evm-polygon"].waitForExistence(timeout: 3), "as redes EVM nao abriram")
        XCTAssertTrue(app.staticTexts["Copiar endereço"].exists, "a tela fechou ao abrir as redes")
        let bitcoin = app.buttons["copiar-bitcoin"]
        XCTAssertTrue(bitcoin.exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "w1-copiar-tela"
        attachment.lifetime = .keepAlways
        add(attachment)
        bitcoin.tap()
        let toast = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Endereço Bitcoin copiado'")).firstMatch
        XCTAssertTrue(toast.waitForExistence(timeout: 5), "sem o aviso de copiado")
        XCTAssertFalse(app.staticTexts["Copiar endereço"].exists, "a tela nao fechou depois de copiar")
    }

    /// Carteira sem saldo: Enviar mostra a ilustracao de nada para enviar e o caminho para receber.
    func testEmptySend() {
        let app = XCUIApplication()
        app.launchArguments = ["-reset", "-demo", "-vazia"]
        app.launch()
        let send = app.buttons["Enviar"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 30))
        send.tap()
        // Sem saldo nenhum, o Enviar so diz que nao ha nada depois de ler todas as redes (com as duas tentativas de quem falhou):
        // ate la, "Lendo os saldos desta carteira.". Com um provedor lento, passa de 30 s (09/12/2026, 18:36). Espera a
        // leitura acabar, e so entao exige a tela de nada para enviar.
        let reading = app.staticTexts["Lendo os saldos desta carteira."]
        let deadline = Date().addingTimeInterval(120)
        while reading.exists && Date() < deadline { sleep(1) }
        XCTAssertFalse(reading.exists, "a leitura dos saldos nao terminou em 2 minutos")
        XCTAssertTrue(app.staticTexts["Ainda não há ativos para enviar"].waitForExistence(timeout: 10), "sem a tela de nada para enviar")
        sleep(2)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "e1-enviar-vazio"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertTrue(app.buttons["Receber"].exists)
    }
}
